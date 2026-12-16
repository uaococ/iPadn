import Foundation
import Combine

@MainActor
final class AppleService: ObservableObject {
    @Published private(set) var accounts: [AppleAccount] = []
    @Published private(set) var activeID: String?
    @Published var accountStorageError: String?
    let signer: SAPSigner
    private var loginInProgress = false
    private(set) var loginDiagnostic = "No login attempted in this session."
    /// Active signed-in account with valid session credentials.
    /// Imported placeholder profiles without tokens never resolve as `active`.
    var active: AppleAccount? { accounts.first { $0.id == activeID && $0.hasValidSession } }
    var guid: String {
        if let value = LocalResources.defaults.string(forKey: LocalResources.guid) { return value }
        let value = Self.randomGUID()
        LocalResources.defaults.set(value, forKey: LocalResources.guid)
        return value
    }
    nonisolated static func randomGUID() -> String {
        (0..<6).map { _ in String(format: "%02X", UInt8.random(in: 0...255)) }.joined()
    }
    /// Replaces the identifier Apple sees for this device.
    func setGUID(_ value: String) throws {
        let id = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard id.count == 12, id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw ToolError.message(AppText.text("设备标识需要是 12 位十六进制字符（0–9、A–F）"))
        }
        objectWillChange.send()
        LocalResources.defaults.set(id, forKey: LocalResources.guid)
    }

    init(signer: SAPSigner) {
        self.signer = signer
        do { accounts = try KeychainStore.load() } catch { accountStorageError = error.localizedDescription }
        activeID = LocalResources.defaults.string(forKey: LocalResources.activeAccount)
        if active?.hasValidSession != true { activeID = nil }
    }

    /// Retries loading accounts from Keychain when launch occurred during a transient
    /// lock or in-place upgrade handoff (zero overhead once accounts are loaded).
    func reloadAccountsIfNeeded() {
        guard accountStorageError != nil || accounts.isEmpty else { return }
        do {
            let loaded = try KeychainStore.load()
            let hadStorageError = accountStorageError != nil
            accountStorageError = nil
            guard !loaded.isEmpty else { return }
            accounts = loaded
            let savedActive = LocalResources.defaults.string(forKey: LocalResources.activeAccount)
            if let savedActive,
               loaded.contains(where: { $0.id == savedActive && $0.hasValidSession }) {
                activeID = savedActive
            } else if hadStorageError,
                      LocalResources.defaults.object(forKey: LocalResources.activeAccount) == nil,
                      let firstValid = loaded.first(where: \.hasValidSession) {
                activeID = firstValid.id
                LocalResources.defaults.set(firstValid.id, forKey: LocalResources.activeAccount)
            } else if active?.hasValidSession != true {
                activeID = nil
            }
        } catch {
            accountStorageError = error.localizedDescription
        }
    }

    /// Session cookies updated by store responses, by account, not yet saved.
    private var liveCookies: [String: String] = [:]
    /// Read-only cookie header snapshots for diagnostic redaction (never leaves the device).
    var liveCookieStringsForRedaction: [String] { Array(liveCookies.values) }
    private var commercePods: [String: String] = [:]
    private var preferredDownloadEndpoints: [String: DownloadEndpoint] = [:]
    private var cookiesSavedAt = Date.distantPast

    func login(email: String, password: String, code: String, useCache: Bool) async throws {
        // Someone is waiting on sign-in; it goes ahead of background signing.
        try await SAPSigner.$userInitiated.withValue(true) {
            try await performLogin(email: email, password: password, code: code, useCache: useCache)
        }
    }
    private func performLogin(email: String, password: String, code: String, useCache: Bool) async throws {
        if accountStorageError != nil {
            do { accounts = try KeychainStore.load(); accountStorageError = nil }
            catch {
                loginDiagnostic = "stage=account-storage; " + AppleAuthentication.errorCode(error)
                throw ToolError.message(AppText.text("本机账号记录无法读取，原记录已保留。"))
            }
        }
        guard !loginInProgress else { throw ToolError.message(AppText.text("另一个账号正在登录，请稍后重试")) }
        loginInProgress = true
        defer { loginInProgress = false }
        let initialAccount = activeID
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty, !password.isEmpty else { throw ToolError.message(AppText.text("请填写 Apple 账号和密码")) }
        guard code.isEmpty || (code.count == 6 && code.allSatisfy({ $0.isASCII && $0.isNumber })) else { throw ToolError.message(AppText.text("请输入 6 位数字验证码")) }
        var stage = "configuration"
        loginDiagnostic = "stage=configuration"
        let raw: [String: Any]
        let response: HTTPURLResponse
        do {
            let deviceID = guid
            let endpoint = try await AppleAuthentication.configuration(guid: deviceID,
                send: { try await HTTPClient.shared.request($0, headers: ["Accept": "application/xml"]) },
                report: { self.loginDiagnostic = $0 })
            stage = "signing"
            loginDiagnostic = "stage=signing"
            let body = try AppleLoginResponse.body(email: email, password: password, code: code, guid: deviceID)
            let signature = try await signer.sign(body, guid: deviceID, useCache: useCache, cacheSignature: false)
            var headers = ["Content-Type": "application/x-apple-plist",
                           "X-Apple-ActionSignature": signature]
            if let storefront = AppleLoginResponse.phoneNumberStorefront(email) { headers["X-Apple-Store-Front"] = storefront }
            stage = "authentication"
            let result = try await AppleAuthentication.withStoreProof(
                endpoint: endpoint,
                baseHeaders: headers,
                loadProof: { try await self.signer.storeProofHeaders(guid: deviceID, useCache: useCache) },
                provisionProof: { challenge in
                    stage = "store-provisioning"
                    self.loginDiagnostic = "stage=store-provisioning"
                    let provisioned = try await self.signer.provisionStoreProof(challenge: challenge, guid: deviceID, useCache: useCache)
                    stage = "authentication"
                    return provisioned
                },
                resetProof: { self.signer.resetStoreProof(guid: deviceID) },
                execute: { headerProvider in
                    try await AppleAuthentication.authenticate(
                        endpoint: endpoint, body: body,
                        makeHeaders: { try await headerProvider(endpoint) },
                        send: { url, body, headers in
                            try await HTTPClient.shared.request(
                                url, method: "POST", body: body, headers: headers,
                                appleRedirects: true, authentication: true,
                                refreshHeaders: headerProvider
                            )
                        },
                        report: { self.loginDiagnostic = $0 }
                    )
                }
            )
            raw = result.0; response = result.1
        } catch is CancellationError {
            loginDiagnostic = "stage=\(stage); cancelled"
            throw CancellationError()
        } catch {
            if Task.isCancelled || isCancellation(error) {
                loginDiagnostic = "stage=\(stage); cancelled"
                throw CancellationError()
            }
            if stage == "signing" || stage == "store-provisioning" {
                loginDiagnostic = "stage=\(stage); " + AppleAuthentication.errorCode(error)
            }
            if stage == "configuration" {
                throw ToolError.message(AppText.text("无法获取 Apple 登录配置，请检查网络后重试。"))
            }
            throw error
        }
        if let failure = AppleLoginResponse.failure(raw, submittedCode: !code.isEmpty) {
            if let codeToken = FailureCodeFilter.safeDiagnosticToken(plistString(raw["failureType"])) {
                loginDiagnostic += "; code=" + codeToken
            }
            loginDiagnostic += "; result=apple-rejected-or-verification-required"
            if (failure as? AppleLoginError) != .verificationRequired {
            }
            throw failure
        }
        var cookieHeaders: [String: String] = [:]
        for (key, value) in response.allHeaderFields { cookieHeaders[String(describing: key)] = String(describing: value) }
        let cookies = response.url.map { HTTPCookie.cookies(withResponseHeaderFields: cookieHeaders, for: $0) } ?? []
        let cookie = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        var resolvedDSID = plistString(raw["dsPersonId"])
        if resolvedDSID.isEmpty,
           let headerDSID = response.value(forHTTPHeaderField: "X-Dsid")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !headerDSID.isEmpty, headerDSID.allSatisfy({ $0.isASCII && $0.isNumber }) {
            resolvedDSID = headerDSID
        }
        if resolvedDSID.isEmpty {
            for item in cookies {
                for prefix in ["mz_at0-", "mz_at_ssl-"] where item.name.hasPrefix(prefix) {
                    let candidate = String(item.name.dropFirst(prefix.count))
                    if !candidate.isEmpty, candidate.allSatisfy({ $0.isASCII && $0.isNumber }) {
                        resolvedDSID = candidate; break
                    }
                }
                if !resolvedDSID.isEmpty { break }
            }
        }
        let info = raw["accountInfo"] as? [String: Any] ?? [:]
        let reportedID = plistString(info["appleId"])
        let passwordToken = plistString(raw["passwordToken"])
        let id = reportedID.isEmpty && !resolvedDSID.isEmpty && !passwordToken.isEmpty ? email : reportedID
        guard !id.isEmpty else {
            throw ToolError.message(AppText.text("Apple 未返回完整登录信息，请重试"))
        }
        guard !resolvedDSID.isEmpty, !passwordToken.isEmpty else {
            throw ToolError.message(AppText.text("Apple 返回的登录凭据不完整，请重新登录"))
        }
        let address = info["address"] as? [String: Any] ?? [:]
        let rawFirstName = plistString(address["firstName"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLastName = plistString(address["lastName"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let name = [rawFirstName, rawLastName].filter { !$0.isEmpty }.joined(separator: " ")
        let normalizedNewID = AppleAccount.normalizedIdentifier(id)
        let existingIndex = accounts.firstIndex { AppleAccount.normalizedIdentifier($0.id) == normalizedNewID }
        let existingAccount = existingIndex.map { accounts[$0] }
        let setStore = response.value(forHTTPHeaderField: "X-Set-Apple-Store-Front")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requestStore = response.value(forHTTPHeaderField: "X-Apple-Request-Store-Front")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // `X-Apple-Request-Store-Front` is only an echo of the client hint;
        // preserve a saved/corrected storefront for the same DSID unless Apple
        // explicitly updates it via `X-Set-Apple-Store-Front` (ipatool).
        let existingSameDSID = existingAccount?.dsid == resolvedDSID ? existingAccount : nil
        let fullStore: String
        if !setStore.isEmpty {
            fullStore = setStore
        } else if let saved = existingSameDSID, !saved.fullStoreFront.isEmpty {
            fullStore = saved.fullStoreFront
        } else if let saved = existingSameDSID, !saved.storeFront.isEmpty {
            fullStore = saved.storeFront
        } else {
            fullStore = requestStore
        }
        let resolvedStoreFront = StoreService.storefrontIdentifier(fullStore)
        let capturedPod = Self.capturePod(from: response, current: "")
        if !capturedPod.isEmpty { commercePods[resolvedDSID] = capturedPod }
        let bothEmpty = rawFirstName.isEmpty && rawLastName.isEmpty
        let resolvedFirst = bothEmpty ? existingSameDSID?.firstName : (rawFirstName.isEmpty ? nil : rawFirstName)
        let resolvedLast = bothEmpty ? existingSameDSID?.lastName : (rawLastName.isEmpty ? nil : rawLastName)
        let rawCredit = plistString(raw["creditDisplay"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCredit: String? = !rawCredit.isEmpty ? rawCredit : (existingSameDSID?.creditDisplay ?? "")
        let account = AppleAccount(id: id, name: name.isEmpty ? (existingSameDSID?.name.isEmpty == false ? existingSameDSID!.name : id) : name,
                                   password: password, cookie: cookie,
                                   dsid: resolvedDSID, passwordToken: passwordToken,
                                   storeFront: resolvedStoreFront, fullStoreFront: fullStore,
                                   firstName: resolvedFirst, lastName: resolvedLast,
                                   creditDisplay: resolvedCredit, creditUpdatedAt: Date())
        var updated = accounts
        if let existingIndex {
            updated[existingIndex] = account
            // Drop any duplicate alias entries if present.
            updated = updated.enumerated().compactMap { offset, item in
                (offset == existingIndex || AppleAccount.normalizedIdentifier(item.id) != normalizedNewID) ? item : nil
            }
        } else {
            updated.insert(account, at: 0)
        }
        try Task.checkCancellation()
        guard activeID == initialAccount else { throw ToolError.message(AppText.text("账号已切换，已停止保存本次登录")) }
        do { try KeychainStore.save(updated) }
        catch {
            loginDiagnostic += "; stage=account-save; " + AppleAuthentication.errorCode(error)
            throw error
        }
        liveCookies[id] = nil
        if let oldID = existingAccount?.id, oldID != id { liveCookies[oldID] = nil }
        accounts = updated; select(id); accountStorageError = nil
        loginDiagnostic += "; result=signed-in"
    }

    func select(_ id: String?) {
        if let id {
            guard let account = accounts.first(where: { $0.id == id }), account.hasValidSession else { return }
            activeID = account.id
        } else {
            activeID = nil
        }
        LocalResources.defaults.set(activeID, forKey: LocalResources.activeAccount)
        signer.clearCache()
    }
    func remove(_ id: String) throws {
        let removed = accounts.first { $0.id == id }
        let updated = accounts.filter { $0.id != id }
        try KeychainStore.save(updated)
        liveCookies.removeValue(forKey: id)
        if let dsid = removed?.dsid, !dsid.isEmpty {
            commercePods.removeValue(forKey: dsid)
            let prefix = "\(dsid):"
            preferredDownloadEndpoints = preferredDownloadEndpoints.filter { !$0.key.hasPrefix(prefix) }
        }
        accounts = updated
        if activeID == id { select(nil) }
    }

    /// Snapshot of freshest in-memory cookies for full backup export.
    func flushedAccountsForBackup() -> [AppleAccount] {
        saveLiveCookies()
        guard !liveCookies.isEmpty else { return accounts }
        return accounts.map { account in
            var copy = account
            if let fresh = liveCookies[account.id] { copy.cookie = fresh }
            return copy
        }
    }

    struct AccountBackupImportOutcome {
        let merge: AccountBackupService.MergeResult
        let restoredDeviceIdentity: Bool
        let addedNeedsReauthCount: Int
        let restoredSessionCount: Int
    }

    @discardableResult
    func importAccountBackup(
        entries: [AccountSessionEntry],
        preferredActiveID: String? = nil,
        deviceGUID: String? = nil,
        storeProofRecords: [String: StoreProofRecord]? = nil,
        policy: AccountBackupConflictPolicy = .skipExisting,
        restoreDeviceIdentity: Bool = false
    ) throws -> AccountBackupImportOutcome {
        let hadValidLocalSession = accounts.contains(where: \.hasValidSession)
        let merged = AccountBackupService.merge(entries: entries, into: accounts, policy: policy)
        if !merged.addedIDs.isEmpty || !merged.updatedIDs.isEmpty || merged.mergedAccounts.count != accounts.count {
            try KeychainStore.save(merged.mergedAccounts)
            for id in merged.updatedIDs + merged.addedIDs {
                liveCookies.removeValue(forKey: id)
            }
            accounts = merged.mergedAccounts
        }

        let currentStillValid = activeID.flatMap { id in accounts.first(where: { $0.id == id && $0.hasValidSession }) } != nil
        if !currentStillValid || policy == .overwriteExisting {
            if let preferred = preferredActiveID,
               let match = accounts.first(where: {
                   AppleAccount.normalizedIdentifier($0.id) == AppleAccount.normalizedIdentifier(preferred) && $0.hasValidSession
               }) {
                select(match.id)
            } else if !currentStillValid,
                      let firstValid = accounts.first(where: \.hasValidSession) {
                select(firstValid.id)
            } else if !currentStillValid {
                activeID = nil
                LocalResources.defaults.set(nil, forKey: LocalResources.activeAccount)
            }
        }

        var didRestoreDeviceIdentity = false
        if restoreDeviceIdentity {
            if let importedProofs = storeProofRecords, !importedProofs.isEmpty {
                signer.restoreStoreProofRecords(
                    importedProofs,
                    preferImported: policy == .overwriteExisting || !hadValidLocalSession
                )
                didRestoreDeviceIdentity = true
            }
            if let targetGUID = AccountBackupService.normalizedDeviceGUID(deviceGUID) {
                if targetGUID != guid {
                    try setGUID(targetGUID)
                    signer.clearCache()
                }
                didRestoreDeviceIdentity = true
            }
        }

        accountStorageError = nil
        let touchedKeys = Set((merged.addedIDs + merged.updatedIDs).map(AppleAccount.normalizedIdentifier))
        let touchedAccounts = accounts.filter { touchedKeys.contains(AppleAccount.normalizedIdentifier($0.id)) }
        let needsReauthCount = touchedAccounts.filter(\.needsReauthentication).count
        let sessionCount = touchedAccounts.filter(\.hasValidSession).count
        return AccountBackupImportOutcome(
            merge: merged,
            restoredDeviceIdentity: didRestoreDeviceIdentity,
            addedNeedsReauthCount: needsReauthCount,
            restoredSessionCount: sessionCount
        )
    }

    func importAccountProfiles(
        _ entries: [AccountProfileEntry],
        policy: AccountBackupConflictPolicy = .skipExisting
    ) throws -> AccountBackupService.MergeResult {
        try importAccountBackup(
            entries: entries.map(AccountSessionEntry.init(from:)),
            policy: policy,
            restoreDeviceIdentity: false
        ).merge
    }

    func importAccountProfiles(
        _ backup: AccountProfileBackup,
        policy: AccountBackupConflictPolicy = .skipExisting
    ) throws -> AccountBackupService.MergeResult {
        try importAccountBackup(
            entries: backup.accounts.map(AccountSessionEntry.init(from:)),
            preferredActiveID: backup.preferredActiveID,
            policy: policy,
            restoreDeviceIdentity: false
        ).merge
    }

    private func requireSignedInAccount(missingMessage: String = AppText.text("请先登录 Apple 账号")) throws -> AppleAccount {
        guard let account = active else { throw ToolError.message(missingMessage) }
        guard account.hasValidSession else { throw AppleAuthError.reauthenticationRequired }
        return account
    }
    /// Apple sends a code to trusted devices only when it is asked to sign in
    /// with the password and no code. Store requests that need verification
    /// (claiming an app, a download) never send one, so the code page must ask
    /// first. Returns false when Apple signed in without needing a code.
    func requestVerificationCode(expectedID: String, useCache: Bool) async throws -> Bool {
        try await SAPSigner.$userInitiated.withValue(true) { try await requestCode(expectedID: expectedID, useCache: useCache) }
    }
    private func requestCode(expectedID: String, useCache: Bool) async throws -> Bool {
        guard let account = active, account.id == expectedID else {
            throw ToolError.message(AppText.text("验证期间账号已改变，请重新选择下载账号"))
        }
        guard !account.password.isEmpty else { throw AppleAuthError.reauthenticationRequired }
        do {
            try await login(email: account.id, password: account.password, code: "", useCache: useCache)
            return false
        } catch AppleLoginError.verificationRequired {
            return true
        }
    }

    func verifyCurrentAccount(code: String, expectedID: String, useCache: Bool) async throws {
        guard let account = active, account.id == expectedID else {
            throw ToolError.message(AppText.text("验证期间账号已改变，请重新选择下载账号"))
        }
        try await login(email: account.id, password: account.password, code: code, useCache: useCache)
    }

    func refresh(_ account: AppleAccount, useCache: Bool) async throws -> AppleAccount {
        guard let currentActive = activeID,
              AppleAccount.normalizedIdentifier(currentActive) == AppleAccount.normalizedIdentifier(account.id) else {
            throw ToolError.message(AppText.text("账号已切换，请重新执行操作"))
        }
        guard !account.password.isEmpty else { throw AppleAuthError.reauthenticationRequired }
        try await login(email: account.id, password: account.password, code: "", useCache: useCache)
        guard let refreshed = active,
              AppleAccount.normalizedIdentifier(refreshed.id) == AppleAccount.normalizedIdentifier(account.id),
              refreshed.hasValidSession else {
            throw AppleAuthError.reauthenticationRequired
        }
        return refreshed
    }

    enum AccountBalanceState: Equatable, Sendable {
        case amount(String)
        case none
        case unavailable
    }

    struct AccountStatusCheckResult: Sendable {
        let accountID: String
        let storeCountry: String?
        let balance: AccountBalanceState
        let checkedAt: Date
    }

    /// Manually verifies a single saved account's session and reads Apple's `creditDisplay`
    /// balance without switching `activeID` or polling in the background.
    func checkAccountStatus(_ account: AppleAccount, useCache: Bool) async throws -> AccountStatusCheckResult {
        guard !account.password.isEmpty else {
            throw AppleAuthError.reauthenticationRequired
        }
        return try await SAPSigner.$userInitiated.withValue(true) {
            try await performSingleAccountStatusCheck(account, useCache: useCache)
        }
    }

    private func performSingleAccountStatusCheck(_ account: AppleAccount, useCache: Bool) async throws -> AccountStatusCheckResult {
        guard !loginInProgress else { throw ToolError.message(AppText.text("另一个账号正在验证，请稍后重试")) }
        loginInProgress = true
        defer { loginInProgress = false }

        let deviceID = guid
        let endpoint = try await AppleAuthentication.configuration(
            guid: deviceID,
            send: { try await HTTPClient.shared.request($0, headers: ["Accept": "application/xml"]) },
            report: { _ in }
        )
        let body = try AppleLoginResponse.body(email: account.id, password: account.password, code: "", guid: deviceID)
        let signature = try await signer.sign(body, guid: deviceID, useCache: useCache, cacheSignature: false)
        var headers = ["Content-Type": "application/x-apple-plist",
                       "X-Apple-ActionSignature": signature]
        if let storefront = AppleLoginResponse.phoneNumberStorefront(account.id) {
            headers["X-Apple-Store-Front"] = storefront
        } else if !account.fullStoreFront.isEmpty {
            headers["X-Apple-Store-Front"] = account.fullStoreFront
        }
        let (raw, response) = try await AppleAuthentication.withStoreProof(
            endpoint: endpoint,
            baseHeaders: headers,
            loadProof: { try await self.signer.storeProofHeaders(guid: deviceID, useCache: useCache) },
            provisionProof: { challenge in
                try await self.signer.provisionStoreProof(challenge: challenge, guid: deviceID, useCache: useCache)
            },
            resetProof: { self.signer.resetStoreProof(guid: deviceID) },
            execute: { headerProvider in
                try await AppleAuthentication.authenticate(
                    endpoint: endpoint, body: body,
                    makeHeaders: { try await headerProvider(endpoint) },
                    send: { url, body, headers in
                        try await HTTPClient.shared.request(
                            url, method: "POST", body: body, headers: headers,
                            appleRedirects: true, authentication: true,
                            refreshHeaders: headerProvider
                        )
                    },
                    report: { _ in }
                )
            }
        )
        if let failure = AppleLoginResponse.failure(raw, submittedCode: false) {
            throw failure
        }

        let rawCredit = plistString(raw["creditDisplay"]).trimmingCharacters(in: .whitespacesAndNewlines)
        var cookieHeaders: [String: String] = [:]
        for (key, value) in response.allHeaderFields { cookieHeaders[String(describing: key)] = String(describing: value) }
        let cookies = response.url.map { HTTPCookie.cookies(withResponseHeaderFields: cookieHeaders, for: $0) } ?? []
        let baseCookie = liveCookies[account.id] ?? account.cookie
        let mergedFreshCookie = cookies.isEmpty ? baseCookie : Self.mergedCookie(baseCookie, with: cookies)
        let freshToken = plistString(raw["passwordToken"])
        let reportedDSID = plistString(raw["dsPersonId"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !account.dsid.isEmpty && !reportedDSID.isEmpty && account.dsid != reportedDSID {
            throw ToolError.message(AppText.text("Apple 返回的登录凭据不完整，请重新登录"))
        }
        let freshDSID = reportedDSID.isEmpty ? account.dsid : reportedDSID
        let setStore = response.value(forHTTPHeaderField: "X-Set-Apple-Store-Front")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fullStore = !setStore.isEmpty ? setStore : (account.fullStoreFront.isEmpty ? account.storeFront : account.fullStoreFront)
        let resolvedStoreFront = StoreService.storefrontIdentifier(fullStore)
        let checkedAt = Date()

        let effectiveToken = freshToken.isEmpty ? account.passwordToken : freshToken
        var resolvedPod = Self.capturePod(from: response, current: commercePods[freshDSID] ?? "")
        if resolvedPod.isEmpty, let cookiePod = Self.cookieValue(named: "itspod", in: mergedFreshCookie),
           cookiePod.allSatisfy({ $0.isASCII && $0.isNumber }) {
            resolvedPod = cookiePod
        }
        if !resolvedPod.isEmpty { commercePods[freshDSID] = resolvedPod }

        // Apple's `authenticate` plist often leaves `creditDisplay` empty even when an account
        // holds store credit. Prefer Apple's structured, language-agnostic Commerce JSON/GraphQL
        // APIs (`account/v1/summary/graphql`, `commerce/addFunds/info`, `account/stackable/paymentInfos`)
        // with legacy `accountSummary` only as last-resort fallback.
        let balanceState: AccountBalanceState
        if case .amount(let formatted) = Self.classifyFormattedBalance(rawCredit) {
            balanceState = .amount(formatted)
        } else if let nestedCredit = Self.extractFormattedBalance(from: raw),
                  case .amount(let formatted) = Self.classifyFormattedBalance(nestedCredit) {
            balanceState = .amount(formatted)
        } else {
            let fetched = try await fetchAccountBalance(
                dsid: freshDSID,
                passwordToken: effectiveToken,
                cookie: mergedFreshCookie,
                storeFront: fullStore,
                pod: resolvedPod,
                guid: deviceID
            )
            if !fetched.pod.isEmpty { commercePods[freshDSID] = fetched.pod }
            balanceState = fetched.state
        }

        let normalized = AppleAccount.normalizedIdentifier(account.id)
        if let idx = accounts.firstIndex(where: { AppleAccount.normalizedIdentifier($0.id) == normalized }) {
            var updated = accounts
            var entry = updated[idx]
            if !entry.dsid.isEmpty && !freshDSID.isEmpty && entry.dsid != freshDSID {
                throw ToolError.message(AppText.text("Apple 返回的登录凭据不完整，请重新登录"))
            }
            let latestCookie = liveCookies[entry.id] ?? entry.cookie
            let finalCookie = cookies.isEmpty ? latestCookie : Self.mergedCookie(latestCookie, with: cookies)
            if !finalCookie.isEmpty { entry.cookie = finalCookie }
            if !freshToken.isEmpty { entry.passwordToken = freshToken }
            if !resolvedStoreFront.isEmpty { entry.storeFront = resolvedStoreFront }
            if !fullStore.isEmpty { entry.fullStoreFront = fullStore }
            switch balanceState {
            case .amount(let formatted):
                entry.creditDisplay = formatted
            case .none:
                entry.creditDisplay = ""
            case .unavailable:
                break
            }
            entry.creditUpdatedAt = checkedAt
            updated[idx] = entry
            try Task.checkCancellation()
            try KeychainStore.save(updated)
            liveCookies[entry.id] = nil
            accounts = updated
        }

        return AccountStatusCheckResult(
            accountID: account.id,
            storeCountry: StoreService.country(forStorefront: resolvedStoreFront),
            balance: balanceState,
            checkedAt: checkedAt
        )
    }

    private nonisolated static func cookieValue(named name: String, in cookieHeader: String) -> String? {
        for part in cookieHeader.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
            if key.caseInsensitiveCompare(name) == .orderedSame {
                let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    /// Classifies a formatted currency string into `.amount` (contains any non-zero digit),
    /// `.none` (explicit zero like "$0.00" / "¥0"), or `nil` (empty / not a numeric amount).
    private nonisolated static func classifyFormattedBalance(_ raw: String?) -> AccountBalanceState? {
        guard let raw else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              cleaned.count <= 32,
              cleaned.contains(where: \.isNumber),
              !cleaned.contains("/"),
              !cleaned.lowercased().contains("http") else {
            return nil
        }
        let hasNonZeroDigit = cleaned.unicodeScalars.contains { scalar in
            scalar.value >= 49 && scalar.value <= 57 // ASCII '1'...'9'
        }
        return hasNonZeroDigit ? .amount(cleaned) : AccountBalanceState.none
    }

    private struct BalanceProbeOutcome: Sendable {
        let state: AccountBalanceState
        let cookie: String
        let pod: String
        let trace: String
    }

    private nonisolated static func sendBuyBalanceRequest(
        pathAndQuery: String,
        method: String,
        body: Data? = nil,
        accept: String = "application/json",
        dsid: String,
        passwordToken: String,
        initialCookie: String,
        storeFront: String,
        initialPod: String,
        guid: String
    ) async throws -> (data: Data, status: Int, cookie: String, pod: String)? {
        var activeCookie = initialCookie
        var activePod = (initialPod.allSatisfy { $0.isASCII && $0.isNumber }) ? initialPod : ""
        var hosts: [String] = []
        if !activePod.isEmpty { hosts.append("p\(activePod)-buy.itunes.apple.com") }
        hosts.append("buy.itunes.apple.com")

        for host in hosts {
            guard var currentURL = URL(string: "https://\(host)\(pathAndQuery)") else { continue }
            do {
                var finalData: Data?
                var finalStatus = 0
                for _ in 0..<5 {
                    try Task.checkCancellation()
                    var headers: [String: String] = [
                        "Accept": accept,
                        "Accept-Language": "en-US,en;q=0.9",
                        "User-Agent": "AppStore/3.0 iOS/18.0 model/iPhone16,1 hwp/t8130 build/22A3354 (6; dt:320)",
                        "X-Dsid": dsid,
                        "iCloud-DSID": dsid,
                        "X-Token": passwordToken,
                        "X-Guid": guid,
                    ]
                    if !storeFront.isEmpty { headers["X-Apple-Store-Front"] = storeFront }
                    if !activeCookie.isEmpty { headers["Cookie"] = activeCookie }
                    if body != nil { headers["Content-Type"] = "application/json; charset=UTF-8" }

                    let (data, resp) = try await HTTPClient.shared.rawRequest(
                        currentURL,
                        method: method,
                        body: body,
                        headers: headers,
                        timeoutInterval: 20
                    )
                    activeCookie = Self.absorbResponseCookies(from: resp, into: activeCookie)
                    let nextPod = Self.capturePod(from: resp, current: activePod)
                    if !nextPod.isEmpty { activePod = nextPod }

                    if [301, 302, 303, 307, 308].contains(resp.statusCode) {
                        guard let location = resp.value(forHTTPHeaderField: "Location"),
                              let next = URL(string: location, relativeTo: currentURL)?.absoluteURL,
                              next.scheme?.lowercased() == "https",
                              let nextHost = next.host?.lowercased(),
                              nextHost == "itunes.apple.com" || nextHost.hasSuffix(".itunes.apple.com") else {
                            finalData = nil
                            finalStatus = 0
                            break
                        }
                        currentURL = next
                        continue
                    }
                    finalData = data
                    finalStatus = resp.statusCode
                    break
                }
                if let data = finalData, (200..<300).contains(finalStatus) {
                    return (data, finalStatus, activeCookie, activePod)
                }
            } catch {
                if isCancellation(error) || Task.isCancelled { throw CancellationError() }
                continue
            }
        }
        return nil
    }

    private func fetchAccountBalance(
        dsid: String,
        passwordToken: String,
        cookie: String,
        storeFront: String,
        pod: String,
        guid: String
    ) async throws -> (state: AccountBalanceState, pod: String) {
        let initialPod = (pod.allSatisfy { $0.isASCII && $0.isNumber }) ? pod : ""
        var activeCookie = cookie
        var activePod = initialPod
        var confirmedZero = false
        var trace: [String] = []

        // Race Tier 1 (Account Settings GraphQL) and Tier 2 (Add Funds Info JSON) concurrently:
        // returns immediately when either yields a positive balance, or returns `.none` once
        // both settle with confirmed zero (avoiding sequential Tier 3/4 latency on 0-balance accounts).
        let primaryOutcome: BalanceProbeOutcome? = await withTaskGroup(of: BalanceProbeOutcome.self) { group in
            group.addTask {
                let graphqlPayload: [String: Any] = [
                    "query": "query requestAccountSummary { account { appleId country } payments { balance balanceWithFreeContentCredit } }"
                ]
                guard let body = try? JSONSerialization.data(withJSONObject: graphqlPayload),
                      let res = try? await Self.sendBuyBalanceRequest(
                        pathAndQuery: "/account/v1/summary/graphql",
                        method: "POST",
                        body: body,
                        dsid: dsid,
                        passwordToken: passwordToken,
                        initialCookie: cookie,
                        storeFront: storeFront,
                        initialPod: initialPod,
                        guid: guid
                      ) else {
                    return BalanceProbeOutcome(state: .unavailable, cookie: cookie, pod: initialPod, trace: "graphql=fail")
                }
                if let root = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
                   let dataNode = root["data"] as? [String: Any],
                   let payments = dataNode["payments"] as? [String: Any] {
                    for candidate in [payments["balance"] as? String, payments["balanceWithFreeContentCredit"] as? String] {
                        if case .amount(let formatted) = Self.classifyFormattedBalance(candidate) {
                            return BalanceProbeOutcome(state: .amount(formatted), cookie: res.cookie, pod: res.pod, trace: "graphql=amount")
                        }
                    }
                    let hasErrors = (root["errors"] as? [Any])?.isEmpty == false
                    if !hasErrors, dataNode["account"] is [String: Any] {
                        return BalanceProbeOutcome(state: .none, cookie: res.cookie, pod: res.pod, trace: "graphql=zero")
                    }
                    return BalanceProbeOutcome(state: .unavailable, cookie: res.cookie, pod: res.pod, trace: "graphql=partial")
                }
                return BalanceProbeOutcome(state: .unavailable, cookie: res.cookie, pod: res.pod, trace: "graphql=unparsed(\(res.status))")
            }

            group.addTask {
                guard let res = try? await Self.sendBuyBalanceRequest(
                    pathAndQuery: "/commerce/addFunds/info?guid=\(guid)",
                    method: "GET",
                    dsid: dsid,
                    passwordToken: passwordToken,
                    initialCookie: cookie,
                    storeFront: storeFront,
                    initialPod: initialPod,
                    guid: guid
                ) else {
                    return BalanceProbeOutcome(state: .unavailable, cookie: cookie, pod: initialPod, trace: "addFunds=fail")
                }
                if let root = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
                   let dataNode = root["data"] as? [String: Any],
                   let attributes = dataNode["attributes"] as? [String: Any],
                   let info = attributes["info"] as? [String: Any] {
                    let formattedStr = (info["current-balance"] as? String)
                        ?? (info["currentBalance"] as? String)
                    if case .amount(let formatted) = Self.classifyFormattedBalance(formattedStr) {
                        return BalanceProbeOutcome(state: .amount(formatted), cookie: res.cookie, pod: res.pod, trace: "addFunds=amount")
                    }
                    let rawNumber = (info["current-balance-raw"] as? NSNumber)?.doubleValue
                        ?? (info["currentBalanceRaw"] as? NSNumber)?.doubleValue
                    if let rawNumber {
                        if rawNumber > 0.0001 {
                            let currency = (info["currency-code-iso3a"] as? String)
                                ?? (info["currencyCodeIso3a"] as? String) ?? ""
                            let formatted = Self.formatCurrencyAmount(rawNumber, currencyCode: currency)
                            return BalanceProbeOutcome(state: .amount(formatted), cookie: res.cookie, pod: res.pod, trace: "addFunds=raw-amount")
                        }
                        return BalanceProbeOutcome(state: .none, cookie: res.cookie, pod: res.pod, trace: "addFunds=zero")
                    }
                    return BalanceProbeOutcome(state: .unavailable, cookie: res.cookie, pod: res.pod, trace: "addFunds=no-raw")
                }
                return BalanceProbeOutcome(state: .unavailable, cookie: res.cookie, pod: res.pod, trace: "addFunds=unparsed(\(res.status))")
            }

            var bestZero: BalanceProbeOutcome?
            var fallbackOutcome: BalanceProbeOutcome?
            for await outcome in group {
                trace.append(outcome.trace)
                if !outcome.pod.isEmpty { activePod = outcome.pod }
                if !outcome.cookie.isEmpty { activeCookie = outcome.cookie }
                switch outcome.state {
                case .amount:
                    group.cancelAll()
                    return outcome
                case .none:
                    bestZero = outcome
                case .unavailable:
                    fallbackOutcome = outcome
                }
            }
            return bestZero ?? fallbackOutcome
        }

        try Task.checkCancellation()
        if let primaryOutcome {
            if case .amount(let formatted) = primaryOutcome.state {
                return (.amount(formatted), activePod)
            }
            if case .none = primaryOutcome.state {
                return (.none, activePod)
            }
        }

        // Tier 3: Official Apple Stackable Payment Infos JSON API (`storeCredit.formattedAmountForDisplay`).
        if let res = try await Self.sendBuyBalanceRequest(
            pathAndQuery: "/account/stackable/paymentInfos",
            method: "GET",
            dsid: dsid,
            passwordToken: passwordToken,
            initialCookie: activeCookie,
            storeFront: storeFront,
            initialPod: activePod,
            guid: guid
        ) {
            activeCookie = res.cookie
            if !res.pod.isEmpty { activePod = res.pod }
            if let root = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
               let dataNode = root["data"] as? [String: Any],
               let attributes = dataNode["attributes"] as? [String: Any] {
                if let storeCredit = attributes["storeCredit"] {
                    if let display = (storeCredit as? [String: Any])?["formattedAmountForDisplay"] as? String,
                       case .amount(let formatted) = Self.classifyFormattedBalance(display) {
                        return (.amount(formatted), activePod)
                    }
                    if let nested = Self.extractFormattedBalance(from: storeCredit),
                       case .amount(let formatted) = Self.classifyFormattedBalance(nested) {
                        return (.amount(formatted), activePod)
                    }
                }
                if attributes["paymentInfos"] != nil || attributes["storefront"] != nil {
                    confirmedZero = true
                    trace.append("paymentInfos=zero")
                }
            } else {
                trace.append("paymentInfos=unparsed(\(res.status))")
            }
        } else {
            trace.append("paymentInfos=fail")
        }

        if confirmedZero {
            return (.none, activePod)
        }

        // Tier 4: Legacy WK1 HTML `accountSummary` fallback only if all modern JSON/GraphQL APIs failed.
        try Task.checkCancellation()
        if let res = try await Self.sendBuyBalanceRequest(
            pathAndQuery: "/WebObjects/MZFinance.woa/wa/accountSummary?guid=\(guid)",
            method: "GET",
            accept: "text/html, application/xml, application/json;q=0.9, */*;q=0.8",
            dsid: dsid,
            passwordToken: passwordToken,
            initialCookie: activeCookie,
            storeFront: storeFront,
            initialPod: activePod,
            guid: guid
        ) {
            if !res.pod.isEmpty { activePod = res.pod }
            if let json = try? JSONSerialization.jsonObject(with: res.data),
               let found = Self.extractFormattedBalance(from: json),
               case .amount(let formatted) = Self.classifyFormattedBalance(found) {
                return (.amount(formatted), activePod)
            }
            if let plist = try? ApplePropertyList.dictionary(res.data),
               let found = Self.extractFormattedBalance(from: plist),
               case .amount(let formatted) = Self.classifyFormattedBalance(found) {
                return (.amount(formatted), activePod)
            }
            let html = String(decoding: res.data, as: UTF8.self)
            if let found = Self.extractBalanceFromHTML(html),
               case .amount(let formatted) = Self.classifyFormattedBalance(found) {
                return (.amount(formatted), activePod)
            }
            if Self.isAuthenticatedAccountSummaryHTML(html) {
                return (.none, activePod)
            }
            trace.append("legacy=unauth(\(res.status))")
        } else {
            trace.append("legacy=fail")
        }

        return (.unavailable, activePod)
    }

    private nonisolated static let formatterLock = NSLock()
    private nonisolated(unsafe) static let rfcDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()
    private nonisolated(unsafe) static let isoDateFormatter = ISO8601DateFormatter()
    private nonisolated(unsafe) static let currencyFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        return formatter
    }()

    private nonisolated static func formatCurrencyAmount(_ amount: Double, currencyCode: String) -> String {
        formatterLock.lock()
        currencyFormatter.currencyCode = currencyCode.isEmpty ? nil : currencyCode
        let formatted = currencyFormatter.string(from: NSNumber(value: amount))
        formatterLock.unlock()
        if let formatted, !formatted.isEmpty {
            return formatted
        }
        return currencyCode.isEmpty
            ? String(format: "%.2f", amount)
            : "\(currencyCode) \(String(format: "%.2f", amount))"
    }

    /// Confirms the returned HTML is a genuine authenticated Apple Account Summary page
    /// (not a sign-in prompt or error page) before reporting "no balance".
    private nonisolated static func isAuthenticatedAccountSummaryHTML(_ html: String) -> Bool {
        let lower = html.lowercased()
        // Reject login/password prompt pages even if their form action references `accountSummary`.
        if lower.contains("type=\"password\"") || lower.contains("type='password'") || lower.contains("name=\"password\"") {
            return false
        }
        let summaryMarkers = [
            "payment information",
            "manage payments",
            "country/region",
            "billing address",
            "apple id summary",
            "apple account summary",
            "付款信息",
            "付款方式",
            "管理付款",
            "国家或地区",
            "账单寄送地址",
            "付款資訊",
            "國家或地區",
            "帳單地址",
            "お支払い情報",
            "お支払い方法を管理",
            "国または地域",
            "결제 정보",
            "국가 또는 지역",
            "ödeme bilgileri",
            "ülke/bölge",
        ]
        return summaryMarkers.contains { lower.contains($0) }
    }

    private nonisolated static func extractBalanceFromHTML(_ html: String) -> String? {
        // Apple's `MZFinance.woa/wa/accountSummary` renders e.g.:
        // `Apple Account Balance:\n ₺933,40 </p>` (or localized equivalents across regions).
        let separator = #"(?:\s*(?:<[^>]+>\s*)*[:：]\s*(?:<[^>]+>\s*)*|\s*</[^>]+>\s*(?:<[^>]+>\s*)*)"#
        let patterns = [
            #"(?:Apple\s+(?:Account|ID)\s+Balance|Store\s+Credit|Account\s+Balance)"# + separator + #"([^<\r\n]+)"#,
            #"(?:Apple\s*(?:账[户号]|帳[戶號]|ID)\s*(?:余额|餘額)|(?:账户|账号|帳戶|帳號|可用|商店)(?:余额|餘額|信用[额額]度)|Apple\s*(?:Account|ID)\s*の?残高|ストアクレジット|Apple\s*(?:계정|ID)\s*잔액|스토어\s*크레딧|Apple\s*(?:Hesabı|Kimliği)\s*Bakiyesi|Hesap\s*Bakiyesi|Solde\s+du\s+compte\s+Apple|Apple\s*Account-Guthaben|Saldo\s+(?:de\s+la\s+cuenta\s+de|da\s+Conta)\s+Apple|Баланс\s+(?:Аккаунта\s+Apple|Apple\s+ID))"# + separator + #"([^<\r\n]+)"#,
            #""creditDisplay"\s*:\s*"([^"]+)""#,
            #""creditBalanceDisplay"\s*:\s*"([^"]+)""#,
            #""formattedBalance"\s*:\s*"([^"]+)""#,
            #"<key>creditDisplay</key>\s*<string>([^<]+)</string>"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
               let r = Range(match.range(at: 1), in: html) {
                let raw = String(html[r])
                    .replacingOccurrences(of: "&nbsp;", with: " ")
                    .replacingOccurrences(of: "&amp;", with: "&")
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty,
                   raw.count <= 28,
                   raw.contains(where: \.isNumber),
                   !raw.contains("/"),
                   !raw.lowercased().contains("http"),
                   raw.filter({ $0 == " " }).count <= 2 {
                    return raw
                }
            }
        }
        return nil
    }

    /// Recursively extracts Apple's formatted store credit string from JSON/plist responses.
    /// Deliberately ignores raw numeric `creditBalance` IDs that map to storefront codes.
    private nonisolated static func extractFormattedBalance(from object: Any, depth: Int = 0) -> String? {
        guard depth < 6 else { return nil }
        let preferredKeys = [
            "creditDisplay",
            "creditBalanceDisplay",
            "formattedBalance",
            "currentBalanceDisplay",
            "accountBalanceDisplay",
            "balanceDisplay",
            "storeCreditDisplay",
            "currentBalance",
            "accountBalance",
            "storeCreditBalance",
        ]
        if let dict = object as? [String: Any] {
            for key in preferredKeys {
                if let text = dict[key] as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, trimmed.contains(where: \.isNumber) {
                        return trimmed
                    }
                }
            }
            // Also check `credit` / `balance` nested object `{ "display": "...", "formatted": "...", "value": ... }`.
            for containerKey in ["credit", "balance", "storeCredit", "accountCredit", "accountSummary", "accountInfo", "data", "account"] {
                if let nested = dict[containerKey],
                   let found = extractFormattedBalance(from: nested, depth: depth + 1) {
                    return found
                }
            }
            // Generic nested dictionary scan for formatted display fields under balance-named nodes.
            for (k, v) in dict where v is [String: Any] || v is [Any] {
                if k.lowercased().contains("balance") || k.lowercased().contains("credit") || k.lowercased().contains("fund") || k.lowercased().contains("payment") {
                    if let found = extractFormattedBalance(from: v, depth: depth + 1) {
                        return found
                    }
                }
            }
        } else if let array = object as? [Any] {
            for item in array {
                if let found = extractFormattedBalance(from: item, depth: depth + 1) {
                    return found
                }
            }
        }
        return nil
    }

    func asset(appID: String, versionID: String?, store: StoreContext, useCache: Bool,
               allowLicenseAcquisition: Bool = true) async throws -> DownloadAsset {
        guard let identifier = UInt64(appID), identifier > 0,
              appID.allSatisfy({ $0.isASCII && $0.isNumber }) else { throw ToolError.message(AppText.text("App ID 只能包含数字")) }
        if let versionID {
            guard let version = UInt64(versionID), version > 0,
                  versionID.allSatisfy({ $0.isASCII && $0.isNumber }) else { throw ToolError.message(AppText.text("版本 ID 只能包含数字")) }
        }
        let account = try requireSignedInAccount()
        var targetVersion = versionID
        var tvListing: StoreApp?
        if store.platform == .tvOS {
            // Always resolve the Apple TV offer in the authenticated account's
            // storefront. The user's chosen search region may differ.
            var accountStore = store
            if let country = StoreService.country(forStorefront: account.storeFront) {
                accountStore.country = country
            }
            tvListing = try? await StoreService.platformApp(appID, store: accountStore)
            if targetVersion == nil { targetVersion = tvListing?.externalVersionID }
            // Delisted Apple TV purchases may have no public catalog offer.
            // Such requests still undergo strict package validation below.
        }
        var asset: DownloadAsset
        let startEndpoint = preferredDownloadEndpoint(account: account, appID: appID)
        do {
            asset = try await fetchAsset(appID: appID, versionID: targetVersion, account: account,
                                         platform: store.platform,
                                         selectedCountry: allowLicenseAcquisition ? store.country : nil,
                                         useCache: useCache, endpoint: startEndpoint, refreshed: false, purchased: false,
                                         allowLicenseAcquisition: allowLicenseAcquisition)
        } catch let error as ToolError where targetVersion == nil && store.platform.usesIOSStore
                    && error.localizedDescription == Self.noOfferMessage {
            // Apple Arcade games may need the current version named (ipatool).
            guard let country = StoreService.country(forStorefront: account.storeFront),
                  let latest = await StoreService.latestIOSVersionID(appID, bundleID: "", country: country, platform: store.platform)
            else { throw error }
            asset = try await fetchAsset(appID: appID, versionID: latest, account: account,
                                         platform: store.platform,
                                         selectedCountry: allowLicenseAcquisition ? store.country : nil,
                                         useCache: useCache, endpoint: startEndpoint, refreshed: false, purchased: false,
                                         allowLicenseAcquisition: allowLicenseAcquisition)
        }
        let reported = asset.platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if store.platform == .tvOS {
            let tvPlatforms = ["tvos", "appletvos", "appletv", "atv9"]
            if !reported.isEmpty && !tvPlatforms.contains(reported) {
                // The standard dispatch can resolve a shared iOS App ID to its
                // iPhone build. Try Apple's alternate version-aware endpoint once
                // before reporting that no verified tvOS file is available.
                if let alternate = try? await fetchAsset(appID: appID, versionID: targetVersion,
                    account: account, platform: store.platform,
                    selectedCountry: allowLicenseAcquisition ? store.country : nil,
                    useCache: useCache, endpoint: .redownload,
                    refreshed: false, purchased: false,
                    allowLicenseAcquisition: allowLicenseAcquisition),
                   alternate.platform.isEmpty || tvPlatforms.contains(alternate.platform.lowercased()) {
                    asset = alternate
                } else {
                    throw ToolError.message(AppText.text("该应用没有可下载的 Apple TV 版本"))
                }
            }
            // A missing platform field is not proof of tvOS compatibility.
            // Final IPA validation still requires UIDeviceFamily to include Apple TV.
            asset.platform = "appletvos"
            // The dispatch response carries the shared App ID's iPhone artwork;
            // show the Apple TV icon instead.
            if let icon = tvListing?.iconURL { asset.app.iconURL = icon }
        } else {
            guard reported.isEmpty || ["ios", "iphoneos", "ipad"].contains(reported) else {
                throw ToolError.message(AppText.text("该应用没有所选平台的版本，请切换平台后重试"))
            }
            asset.platform = store.platform == .iPadOS ? "ipad" : "ios"
        }
        return asset
    }

    /// Best-effort artwork URL lookup for an already-owned delisted app via its
    /// authenticated download ticket. Never refreshes credentials, never triggers
    /// 2FA, and never acquires a license.
    func ticketArtworkURL(appID: String, useCache: Bool) async -> URL? {
        guard let identifier = UInt64(appID), identifier > 0,
              appID.allSatisfy({ $0.isASCII && $0.isNumber }),
              let account = active, !account.dsid.isEmpty else { return nil }
        guard let asset = try? await fetchAsset(
            appID: appID,
            versionID: nil,
            account: account,
            platform: .iOS,
            selectedCountry: nil,
            useCache: useCache,
            endpoint: .entDownload,
            refreshed: true,
            purchased: false,
            allowLicenseAcquisition: false
        ) else { return nil }
        return asset.app.iconURL
    }

    private enum DownloadEndpoint: Equatable {
        case entDownload
        case volumeStore
        case redownload
        case updateProduct
        case backgroundUpdate

        var stage: String {
            switch self {
            case .entDownload: return "download"
            case .volumeStore: return "download-volume"
            case .redownload: return "download-redownload"
            case .updateProduct: return "download-update"
            case .backgroundUpdate: return "download-fallback"
            }
        }

        var versionKey: String {
            switch self {
            case .entDownload, .volumeStore: return "externalVersionId"
            case .redownload, .updateProduct, .backgroundUpdate: return "appExtVrsId"
            }
        }

        var nextFallback: DownloadEndpoint? {
            switch self {
            case .entDownload: return .volumeStore
            case .volumeStore: return .redownload
            case .redownload: return .updateProduct
            case .updateProduct: return .backgroundUpdate
            case .backgroundUpdate: return nil
            }
        }
    }

    private func preferredDownloadEndpoint(account: AppleAccount, appID: String) -> DownloadEndpoint {
        guard !account.dsid.isEmpty else { return .entDownload }
        return preferredDownloadEndpoints["\(account.dsid):\(appID)"] ?? .entDownload
    }

    private func rememberPreferredDownloadEndpoint(_ endpoint: DownloadEndpoint, account: AppleAccount, appID: String) {
        guard !account.dsid.isEmpty, endpoint != .entDownload else { return }
        if preferredDownloadEndpoints.count >= 256 { preferredDownloadEndpoints.removeAll() }
        preferredDownloadEndpoints["\(account.dsid):\(appID)"] = endpoint
    }

    private func downloadEndpointURL(_ endpoint: DownloadEndpoint, account: AppleAccount, guid: String) -> URL {
        let base: String
        switch endpoint {
        case .entDownload:
            base = "https://downloaddispatch.itunes.apple.com/WebObjects/DownloadDispatch.woa/wa/ent/download"
        case .volumeStore:
            base = volumeStoreDownloadURL(for: account).absoluteString
        case .redownload:
            base = "https://downloaddispatch.itunes.apple.com/r/redownload"
        case .updateProduct:
            base = "https://downloaddispatch.itunes.apple.com/up/updateProduct"
        case .backgroundUpdate:
            base = "https://downloaddispatch.itunes.apple.com/up/backgroundUpdateProduct"
        }
        return URL(string: base + "?guid=" + guid)!
    }

    nonisolated static func normalizedDownloadFailure(_ raw: [String: Any]) -> String {
        let items = raw["songList"] as? [[String: Any]] ?? []
        var failure = plistString(raw["failureType"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if failure.isEmpty && items.isEmpty,
           let metrics = raw["metrics"] as? [String: Any] {
            failure = plistString(metrics["messageCode"]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !items.isEmpty || !failure.isEmpty {
            return failure
        }
        let message = plistString(raw["customerMessage"])
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let lower = message.lowercased()
        if lower == "sign in to the itunes store" || lower == "sign-in required" {
            return "2042"
        }
        let unavailable = "Redownload Unavailable with This Apple Account"
        let dialog = raw["dialog"] as? [String: Any]
        let dialogMessage = plistString(dialog?["message"])
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let dialogExplanation = plistString(dialog?["explanation"])
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        if message == unavailable ||
            (dialogMessage == unavailable &&
             dialogExplanation == "This redownload is not available for this Apple Account either because it was bought by a different user or the item was refunded or cancelled.") {
            return "9610"
        }
        return ""
    }

    nonisolated static func isUnavailableDownloadResponse(_ raw: [String: Any], normalizedFailure: String) -> Bool {
        guard normalizedFailure.isEmpty else { return false }
        let items = raw["songList"] as? [[String: Any]] ?? []
        guard items.isEmpty else { return false }
        let message = plistString(raw["customerMessage"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return message == "no longer available" || message.hasSuffix(" no longer available")
    }

    private func fetchAsset(appID: String, versionID: String?, account: AppleAccount,
                            platform: AppPlatform, selectedCountry: String?,
                            useCache: Bool, endpoint: DownloadEndpoint, refreshed: Bool, purchased: Bool,
                            allowLicenseAcquisition: Bool,
                            postPurchaseRetries: Int = 0,
                            sawForbidden: Bool = false) async throws -> DownloadAsset {
        guard activeID == account.id else { throw ToolError.message(AppText.text("账号已切换，请重新执行下载")) }
        let deviceID = guid
        var effectiveVersionID = versionID
        if effectiveVersionID == nil,
           platform.usesIOSStore,
           endpoint == .redownload || endpoint == .updateProduct,
           let country = StoreService.country(forStorefront: account.storeFront) {
            effectiveVersionID = await StoreService.latestIOSVersionID(appID, bundleID: "", country: country, platform: platform)
            try Task.checkCancellation()
        }
        if endpoint == .updateProduct, effectiveVersionID == nil {
            if let next = endpoint.nextFallback {
                return try await fetchAsset(
                    appID: appID, versionID: versionID, account: account,
                    platform: platform, selectedCountry: selectedCountry,
                    useCache: useCache, endpoint: next, refreshed: refreshed, purchased: purchased,
                    allowLicenseAcquisition: allowLicenseAcquisition,
                    postPurchaseRetries: postPurchaseRetries, sawForbidden: sawForbidden
                )
            }
        }
        var payload: [String: Any]
        let serial = DownloadSerial.serialNumber(guid: deviceID) ?? "0"
        if endpoint == .entDownload {
            guard !account.dsid.isEmpty else { throw ToolError.message(AppText.text("登录已过期，请重新登录")) }
            let kbsync = try await signer.kbsync(guid: deviceID, dsid: account.dsid, useCache: useCache)
            // Match ipatool's ent/download payload (string Adam ID, derived serial, creditDisplay, kbsync).
            // Using a derived serial + kbsync also ensures Apple mints a classic account-bound `sinf`
            // (decryptable via FairPlay) instead of a non-personalized `UUID` universal SINF.
            payload = [
                "creditDisplay": "",
                "guid": deviceID,
                "kbsync": kbsync,
                "salableAdamId": appID,
                "serialNumber": serial
            ]
        } else {
            payload = [
                "creditDisplay": "",
                "guid": deviceID,
                "salableAdamId": NSNumber(value: UInt64(appID) ?? 0),
                "serialNumber": endpoint == .volumeStore ? serial : "0"
            ]
            if endpoint == .volumeStore, !account.dsid.isEmpty,
               let kbsync = try? await signer.kbsync(guid: deviceID, dsid: account.dsid, useCache: useCache) {
                payload["kbsync"] = kbsync
            }
        }
        if let effectiveVersionID {
            payload[endpoint.versionKey] = effectiveVersionID
        }
        try Task.checkCancellation()
        guard let live = active, live.id == account.id, live.dsid == account.dsid, guid == deviceID,
              live.storeFront == account.storeFront else {
            throw ToolError.message(AppText.text("账号已切换，请重新执行下载"))
        }
        var headers = authHeaders(live)
        headers["Content-Type"] = endpoint == .entDownload
            ? "application/x-www-form-urlencoded; charset=utf-8"
            : "application/x-apple-plist"
        let requestURL = downloadEndpointURL(endpoint, account: live, guid: deviceID)
        let stage = endpoint.stage
        let raw: [String: Any], response: HTTPURLResponse
        do {
            (raw, response) = try await storePlist(requestURL,
                body: HTTPClient.encodePlist(payload), headers: headers, guid: deviceID, useCache: useCache)
        } catch let error as HTTPStatusError {
            let nextSawForbidden = sawForbidden || error.code == 403
            if (error.code == 403 || error.code == 404 || error.code == 500),
               let next = endpoint.nextFallback {
                return try await fetchAsset(
                    appID: appID, versionID: effectiveVersionID ?? versionID, account: live,
                    platform: platform, selectedCountry: selectedCountry,
                    useCache: useCache, endpoint: next, refreshed: refreshed, purchased: purchased,
                    allowLicenseAcquisition: allowLicenseAcquisition,
                    postPurchaseRetries: postPurchaseRetries, sawForbidden: nextSawForbidden
                )
            }
            if nextSawForbidden, platform.usesIOSStore, allowLicenseAcquisition,
               let country = StoreService.country(forStorefront: live.storeFront) {
                let current = await StoreService.catalogVersion(appID, bundleID: "", country: country,
                                                                platform: platform, arcadeOnly: true)
                try Task.checkCancellation()
                if current != nil {
                    guard let stillLive = active, stillLive.id == account.id, stillLive.dsid == account.dsid,
                          stillLive.storeFront == account.storeFront else {
                        throw ToolError.message(AppText.text("账号已切换，请重新执行下载"))
                    }
                    throw ArcadeDownloadDenied()
                }
            }
            throw error
        }
        let failure = Self.normalizedDownloadFailure(raw)
        if AppleAuthError.requiresReauthentication(raw) {
            throw AppleAuthError.reauthenticationRequired
        }
        // Still expired right after a refresh: only signing in again can help.
        if Self.isSessionExpiredFailure(failure), refreshed {
            throw AppleAuthError.reauthenticationRequired
        }
        if Self.isSessionExpiredFailure(failure), !refreshed {
            let refreshedAccount: AppleAccount
            do { refreshedAccount = try await refresh(account, useCache: useCache) }
            catch {
                if error is AppleLoginError || error is AppleAuthError || error is CancellationError
                    || error is ToolError || error is HTTPStatusError
                    || (error as NSError).domain == NSURLErrorDomain { throw error }
                // The saved password no longer works (changed or wrong): ask for it.
                throw AppleAuthError.reauthenticationRequired
            }
            return try await fetchAsset(appID: appID, versionID: versionID, account: refreshedAccount,
                platform: platform, selectedCountry: selectedCountry,
                useCache: useCache, endpoint: endpoint, refreshed: true, purchased: purchased,
                allowLicenseAcquisition: allowLicenseAcquisition,
                postPurchaseRetries: postPurchaseRetries, sawForbidden: sawForbidden)
        }
        if Self.shouldAcquireLicense(failure: failure, purchased: purchased,
                                     allowLicenseAcquisition: allowLicenseAcquisition) {
            // A missing license does not mean the login session is expired. Refreshing
            // here always calls authenticate and can trigger an invisible 2FA prompt.
            // Acquire the free license using the current valid account first.
            guard activeID == account.id else { throw ToolError.message(AppText.text("账号已切换，请重新执行下载")) }
            let updatedAccount = try await acquireFreeApp(appID, account: account, platform: platform,
                                                          selectedCountry: selectedCountry, useCache: useCache)
            return try await fetchAsset(appID: appID, versionID: versionID, account: updatedAccount,
                platform: platform, selectedCountry: selectedCountry,
                useCache: useCache, endpoint: .entDownload, refreshed: refreshed, purchased: true,
                allowLicenseAcquisition: allowLicenseAcquisition,
                postPurchaseRetries: Self.maxPostPurchaseRetries)
        }
        // Apple's buyProduct entitlement propagation to downloaddispatch frequently lags 0.5-2s,
        // especially when immediately requesting a historical externalVersionId.
        if Self.shouldRetryPostPurchase(failure: failure, purchased: purchased, retriesRemaining: postPurchaseRetries) {
            try await Task.sleep(nanoseconds: Self.postPurchaseRetryDelayNanoseconds(retriesRemaining: postPurchaseRetries))
            try Task.checkCancellation()
            guard activeID == account.id else { throw ToolError.message(AppText.text("账号已切换，请重新执行下载")) }
            return try await fetchAsset(appID: appID, versionID: versionID, account: account,
                platform: platform, selectedCountry: selectedCountry,
                useCache: useCache, endpoint: endpoint, refreshed: refreshed, purchased: true,
                allowLicenseAcquisition: allowLicenseAcquisition,
                postPurchaseRetries: postPurchaseRetries - 1, sawForbidden: sawForbidden)
        }
        // Viewing a version list never claims a license; say what is missing.
        if failure == "9610" && !allowLicenseAcquisition { throw AppleLicenseError.notOwned }
        if Self.isUnavailableDownloadResponse(raw, normalizedFailure: failure),
           let next = endpoint.nextFallback {
            return try await fetchAsset(appID: appID, versionID: effectiveVersionID ?? versionID, account: live,
                platform: platform, selectedCountry: selectedCountry,
                useCache: useCache, endpoint: next, refreshed: refreshed, purchased: purchased,
                allowLicenseAcquisition: allowLicenseAcquisition,
                postPurchaseRetries: postPurchaseRetries, sawForbidden: sawForbidden)
        }
        if allowLicenseAcquisition,
           let regionalError = await diagnoseStorefrontFailure(failure, appID: appID, platform: platform,
                                                               account: account, selectedCountry: selectedCountry) {
            throw regionalError
        }
        if let error = HTTPClient.appleFailure(raw) {
            throw error
        }
        guard let song = (raw["songList"] as? [[String: Any]])?.first else {
            if purchased && postPurchaseRetries > 0 {
                try await Task.sleep(nanoseconds: Self.postPurchaseRetryDelayNanoseconds(retriesRemaining: postPurchaseRetries))
                try Task.checkCancellation()
                guard activeID == account.id else { throw ToolError.message(AppText.text("账号已切换，请重新执行下载")) }
                return try await fetchAsset(appID: appID, versionID: versionID, account: account,
                    platform: platform, selectedCountry: selectedCountry,
                    useCache: useCache, endpoint: endpoint, refreshed: refreshed, purchased: true,
                    allowLicenseAcquisition: allowLicenseAcquisition,
                    postPurchaseRetries: postPurchaseRetries - 1, sawForbidden: sawForbidden)
            }
            if let next = endpoint.nextFallback {
                return try await fetchAsset(appID: appID, versionID: effectiveVersionID ?? versionID, account: live,
                    platform: platform, selectedCountry: selectedCountry,
                    useCache: useCache, endpoint: next, refreshed: refreshed, purchased: purchased,
                    allowLicenseAcquisition: allowLicenseAcquisition,
                    sawForbidden: sawForbidden)
            }
            if sawForbidden, platform.usesIOSStore, allowLicenseAcquisition,
               let country = StoreService.country(forStorefront: live.storeFront),
               await StoreService.catalogVersion(appID, bundleID: "", country: country,
                                                 platform: platform, arcadeOnly: true) != nil {
                throw ArcadeDownloadDenied()
            }
            throw ToolError.message(Self.noOfferMessage)
        }
        guard let url = URL(string: plistString(song["URL"])), url.scheme == "https",
              var metadata = song["metadata"] as? [String: Any] else { throw ToolError.message(AppText.text("暂时无法下载，请稍后重试")) }
        guard activeID == account.id else { throw ToolError.message(AppText.text("账号已切换，请重新执行下载")) }
        if endpoint != .entDownload {
            rememberPreferredDownloadEndpoint(endpoint, account: live, appID: appID)
        }
        metadata = Self.purchaseMetadata(metadata, account: account, appID: appID,
                                         purchaseDate: song["purchaseDate"] as? Date ?? Date())
        let externalID = plistString(metadata["softwareVersionExternalIdentifier"])
        if let requested = versionID, !externalID.isEmpty, externalID != requested {
            throw ToolError.message(AppText.text("所选版本暂时无法下载，请换个版本重试"))
        }
        let artwork = song["artwork-urls"] as? [String: Any]
        let defaultArt = artwork?["default"] as? [String: Any]
        let assetInfo = song["asset-info"] as? [String: Any]
        let rawShort = plistString(metadata["bundleShortVersionString"])
        let rawBuild = plistString(metadata["bundleVersion"])
        let resolvedVersion = VersionService.reconcileTicketVersion(shortVersion: rawShort, buildVersion: rawBuild)
        let app = StoreApp(id: plistString(song["songId"]).isEmpty ? appID : plistString(song["songId"]),
            name: plistString(metadata["bundleDisplayName"]), bundleID: plistString(metadata["softwareVersionBundleId"]),
            version: resolvedVersion.isEmpty ? rawShort : resolvedVersion, iconURL: StoreService.icon(plistString(defaultArt?["url"])),
            size: (assetInfo?["file-size"] as? NSNumber)?.int64Value ?? 0,
            minimumOS: plistString(metadata["minimumOSVersion"] ?? metadata["minimumOsVersion"]), externalVersionID: externalID,
            bundleVersion: rawBuild.isEmpty ? nil : rawBuild)
        // The server order is positional: SC_Info/Manifest.plist.SinfPaths
        // uses the same order. Sorting by the opaque `id`, or compacting a
        // missing item, assigns licenses to the wrong extension/framework.
        let sinfs = try Self.mobileSinfs(song["sinfs"] as? [[String: Any]] ?? [])
        let sinf = sinfs[0]
        let encodedMetadata: Data = try (try? PropertyListSerialization.data(fromPropertyList: metadata, format: .binary, options: 0))
            ?? HTTPClient.encodePlist(metadata)
        return DownloadAsset(app: app, url: url, sinf: sinf, sinfs: sinfs, metadata: encodedMetadata,
            externalVersionIDs: (metadata["softwareVersionExternalIdentifiers"] as? [Any] ?? []).map { plistString($0) },
            platform: plistString(metadata["software-platform"]), account: account.id)
    }

    struct VersionTicket: Sendable {
        let url: URL
        let displayVersion: String
        let rawShortVersion: String
        let buildVersion: String
        let fileSize: Int64?
    }

    /// Download ticket for one version, used only to read that version's
    /// Info.plist. Unlike a download it never acquires a license or signs in
    /// again, so browsing a version list cannot trigger a verification prompt.
    func versionTicket(appID: String, versionID: String, useCache: Bool) async throws -> URL {
        try await versionTicketDetails(appID: appID, versionID: versionID, useCache: useCache).url
    }

    func versionTicketDetails(appID: String, versionID: String, useCache: Bool) async throws -> VersionTicket {
        guard let account = active, account.hasValidSession else { throw AppleAuthError.reauthenticationRequired }
        guard let app = UInt64(appID), app > 0, UInt64(versionID).map({ $0 > 0 }) == true else {
            throw ToolError.message(AppText.text("版本 ID 只能包含数字"))
        }
        let deviceID = guid
        let start = preferredDownloadEndpoint(account: account, appID: appID)
        return try await fetchVersionTicketDetails(
            appID: appID, appNumber: app, versionID: versionID,
            account: account, deviceID: deviceID, useCache: useCache,
            endpoint: start
        )
    }

    private func fetchVersionTicketDetails(appID: String, appNumber: UInt64, versionID: String,
                                           account: AppleAccount, deviceID: String, useCache: Bool,
                                           endpoint: DownloadEndpoint) async throws -> VersionTicket {
        try Task.checkCancellation()
        guard activeID == account.id else { throw CancellationError() }
        let payload: [String: Any]
        if endpoint == .entDownload {
            let kbsync = try await signer.kbsync(guid: deviceID, dsid: account.dsid, useCache: useCache)
            try Task.checkCancellation()
            guard activeID == account.id else { throw CancellationError() }
            let serial = DownloadSerial.serialNumber(guid: deviceID) ?? "0"
            payload = [
                "creditDisplay": "",
                "guid": deviceID,
                "kbsync": kbsync,
                "salableAdamId": appID,
                "serialNumber": serial,
                "externalVersionId": versionID
            ]
        } else {
            payload = [
                "creditDisplay": "",
                "guid": deviceID,
                "salableAdamId": NSNumber(value: appNumber),
                "serialNumber": "0",
                endpoint.versionKey: versionID
            ]
        }
        var headers = authHeaders(account)
        headers["Content-Type"] = endpoint == .entDownload
            ? "application/x-www-form-urlencoded; charset=utf-8"
            : "application/x-apple-plist"
        let requestURL = downloadEndpointURL(endpoint, account: account, guid: deviceID)
        let raw: [String: Any], response: HTTPURLResponse
        do {
            (raw, response) = try await storePlist(
                requestURL,
                body: HTTPClient.encodePlist(payload), headers: headers, guid: deviceID, useCache: useCache)
        } catch let error as HTTPStatusError where (error.code == 403 || error.code == 404 || error.code == 500) {
            if let next = endpoint.nextFallback {
                guard activeID == account.id else { throw CancellationError() }
                return try await fetchVersionTicketDetails(
                    appID: appID, appNumber: appNumber, versionID: versionID,
                    account: account, deviceID: deviceID, useCache: useCache,
                    endpoint: next
                )
            }
            throw error
        }
        try Task.checkCancellation()
        guard activeID == account.id else { throw CancellationError() }
        let failure = Self.normalizedDownloadFailure(raw)
        if AppleAuthError.requiresReauthentication(raw) || Self.isSessionExpiredFailure(failure) {
            throw AppleAuthError.reauthenticationRequired
        }
        if failure == "9610" { throw AppleLicenseError.notOwned }
        if Self.isUnavailableDownloadResponse(raw, normalizedFailure: failure),
           let next = endpoint.nextFallback {
            guard activeID == account.id else { throw CancellationError() }
            return try await fetchVersionTicketDetails(
                appID: appID, appNumber: appNumber, versionID: versionID,
                account: account, deviceID: deviceID, useCache: useCache,
                endpoint: next
            )
        }
        if let error = HTTPClient.appleFailure(raw) {
            throw error
        }
        guard let song = (raw["songList"] as? [[String: Any]])?.first,
              let url = URL(string: plistString(song["URL"])), url.scheme == "https",
              let metadata = song["metadata"] as? [String: Any],
              [versionID, ""].contains(plistString(metadata["softwareVersionExternalIdentifier"])) else {
            if let next = endpoint.nextFallback {
                guard activeID == account.id else { throw CancellationError() }
                return try await fetchVersionTicketDetails(
                    appID: appID, appNumber: appNumber, versionID: versionID,
                    account: account, deviceID: deviceID, useCache: useCache,
                    endpoint: next
                )
            }
            throw ToolError.message(AppText.text("Apple 没有返回该版本的信息"))
        }
        if endpoint != .entDownload {
            rememberPreferredDownloadEndpoint(endpoint, account: account, appID: appID)
        }
        let sanitizedShort = VersionService.sanitizedVersion(plistString(metadata["bundleShortVersionString"]), rejectingID: versionID)
        let sanitizedBuild = VersionService.sanitizedVersion(plistString(metadata["bundleVersion"]), rejectingID: versionID)
        let rawShortVersion = sanitizedShort == AppVersion.unknown ? "" : sanitizedShort
        let buildVersion = sanitizedBuild == AppVersion.unknown ? "" : sanitizedBuild
        let displayVersion = VersionService.reconcileTicketVersion(shortVersion: rawShortVersion, buildVersion: buildVersion)
        let assetInfo = song["asset-info"] as? [String: Any]
        let fileSize = (assetInfo?["file-size"] as? NSNumber)?.int64Value
        return VersionTicket(url: url,
                             displayVersion: displayVersion,
                             rawShortVersion: rawShortVersion,
                             buildVersion: buildVersion,
                             fileSize: fileSize.flatMap { $0 > 0 ? $0 : nil })
    }

    static var noOfferMessage: String { AppText.text("Apple 没有返回该版本的下载信息") }

    nonisolated static func mobileSinfs(_ records: [[String: Any]]) throws -> [Data] {
        func bytes(_ value: Any?) -> Data? {
            if let value = value as? Data { return value.isEmpty ? nil : value }
            if let encoded = value as? String,
               let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), !data.isEmpty {
                return data
            }
            return nil
        }
        guard !records.isEmpty else { throw ToolError.message(AppText.text("此账号没有该应用的下载授权")) }
        var result: [Data] = []
        result.reserveCapacity(records.count)
        for record in records {
            guard let data = bytes(record["sinf"]) else {
                // Never shift later records into this record's path.
                throw ToolError.message(AppText.text("应用的多组件下载授权不完整，请重新下载"))
            }
            result.append(data)
        }
        return result
    }

    /// The iTunesMetadata.plist Apple's own clients (iTunes, App Store) write.
    /// installd records the purchaser from `com.apple.iTunesStore.downloadInfo`;
    /// without it App Store does not recognize the installed app as its own,
    /// shows a download button and never offers updates.
    nonisolated static func purchaseMetadata(_ source: [String: Any], account: AppleAccount, appID: String = "",
                                             purchaseDate: Date) -> [String: Any] {
        var metadata = source
        let parts = account.name == account.id ? [] : account.name.split(separator: " ", maxSplits: 1).map(String.init)
        let dsidNum = UInt64(account.dsid).map(NSNumber.init(value:)) ?? NSNumber(value: 0)
        var info: [String: Any] = [
            "AppleID": account.id, "UserName": account.id,
            "DSPersonID": dsidNum, "DownloaderID": dsidNum, "PurchaserID": dsidNum,
            "FamilyID": NSNumber(value: 0)
        ]
        if let first = parts.first { info["FirstName"] = first }
        if parts.count > 1 { info["LastName"] = parts[1] }
        let storeFront = account.fullStoreFront.isEmpty ? account.storeFront : account.fullStoreFront
        if !storeFront.isEmpty { info["AccountStoreFront"] = storeFront }
        Self.formatterLock.lock()
        let purchaseDateString = Self.isoDateFormatter.string(from: purchaseDate)
        Self.formatterLock.unlock()
        metadata["com.apple.iTunesStore.downloadInfo"] = ["accountInfo": info, "purchaseDate": purchaseDateString]
        metadata["appleId"] = account.id
        metadata["apple-id"] = account.id
        metadata["userName"] = account.id
        if dsidNum.uint64Value > 0 {
            metadata["DSPersonID"] = dsidNum
            metadata["downloader-id"] = dsidNum
            metadata["purchaser-id"] = dsidNum
        }
        if let currentItem = metadata["itemId"] {
            if let str = currentItem as? String, let num = UInt64(str) {
                metadata["itemId"] = NSNumber(value: num)
            }
        } else if let idNum = UInt64(appID) {
            metadata["itemId"] = NSNumber(value: idNum)
        }
        if metadata["purchaseDate"] == nil { metadata["purchaseDate"] = purchaseDate }
        return metadata
    }

    static func shouldAcquireLicense(failure: String, purchased: Bool,
                                     allowLicenseAcquisition: Bool) -> Bool {
        failure == "9610" && !purchased && allowLicenseAcquisition
    }

    nonisolated static let maxPostPurchaseRetries = 3

    nonisolated static func shouldRetryPostPurchase(failure: String, purchased: Bool, retriesRemaining: Int) -> Bool {
        failure == "9610" && purchased && retriesRemaining > 0
    }

    nonisolated static func postPurchaseRetryDelayNanoseconds(retriesRemaining: Int) -> UInt64 {
        let attempt = max(0, maxPostPurchaseRetries - retriesRemaining)
        let seconds: [Double] = [0.8, 1.5, 2.5]
        let delay = seconds[min(attempt, seconds.count - 1)]
        return UInt64(delay * 1_000_000_000)
    }

    /// Apple failure codes that indicate an expired/unverified store session
    /// (aligned with ipatool: 2034 password token expired, 2042 sign-in
    /// required, 1008 device verification failed).
    nonisolated static func isSessionExpiredFailure(_ failureType: String) -> Bool {
        ["1008", "2034", "2042"].contains(failureType)
    }

    /// Parses Apple's `MZCommerce.CountryMismatch` (`failureType == "-128"`)
    /// redirect (`https://itunes.apple.com/WebObjects/MZStore.woa/wa/resetAndRedirect?dsf=<id>`)
    /// into a corrected `(storeFront, fullStoreFront)` pair preserving any
    /// language/platform suffix (e.g. `-1,34`). Never follows arbitrary URLs
    /// or infers countries from localized dialog text.
    nonisolated static func purchaseStorefrontCorrection(
        _ response: [String: Any],
        currentFullStoreFront: String,
        currentStoreFront: String
    ) -> (storeFront: String, fullStoreFront: String)? {
        guard plistString(response["failureType"]) == "-128" else { return nil }
        let metrics = response["metrics"] as? [String: Any]
        guard plistString(metrics?["dialogId"]) == "MZCommerce.CountryMismatch" else { return nil }
        let dialog = response["dialog"] as? [String: Any]
        let okAction = dialog?["okButtonAction"] as? [String: Any]
        guard plistString(okAction?["kind"]) == "Goto" else { return nil }
        let rawURL = plistString(okAction?["url"])
        guard let components = URLComponents(string: rawURL),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "itunes.apple.com",
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil,
              components.fragment == nil,
              components.percentEncodedPath == "/WebObjects/MZStore.woa/wa/resetAndRedirect" else {
            return nil
        }
        let dsfItems = (components.queryItems ?? []).filter { $0.name == "dsf" }
        guard dsfItems.count == 1, let identifier = dsfItems.first?.value,
              let number = UInt32(identifier), number > 0, String(number) == identifier else {
            return nil
        }
        let trimmedFull = currentFullStoreFront.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedShort = currentStoreFront.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = trimmedFull.isEmpty ? trimmedShort : trimmedFull
        let previous = StoreService.storefrontIdentifier(current)
        guard identifier != previous else { return nil }
        let suffix = current.hasPrefix(previous) ? String(current.dropFirst(previous.count)) : ""
        return (storeFront: identifier, fullStoreFront: identifier + suffix)
    }

    /// Identifies Apple's `buyProductFailure` action requesting acceptance of
    /// updated App Store Terms & Conditions (`termsPage`) or failure code `3038`.
    nonisolated static func isPurchaseTermsAction(_ response: [String: Any]) -> Bool {
        if plistString(response["failureType"]) == "3038" { return true }
        guard plistString(response["jingleDocType"]) == "buyProductFailure" else { return false }
        let action = response["action"] as? [String: Any]
        guard plistString(action?["kind"]) == "Goto" else { return false }
        let rawURL = plistString(action?["url"])
        guard let components = URLComponents(string: rawURL),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(),
              AppleAuthentication.isBuyHost(host),
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil,
              components.fragment == nil,
              components.percentEncodedPath == "/WebObjects/MZFinance.woa/wa/com.apple.jingle.app.finance.DirectAction/termsPage" else {
            return false
        }
        return true
    }

    /// Identifies Apple's delinquent-billing rejection (`failureType == "2021"` or
    /// `metrics.dialogId == "MZCommerce.DelinquentPurchase"`), where an unpaid balance or
    /// billing problem blocks even free app acquisitions until resolved in system App Store.
    nonisolated static func isPurchaseDelinquentBillingAction(_ response: [String: Any]) -> Bool {
        if plistString(response["failureType"]) == "2021" { return true }
        let metrics = response["metrics"] as? [String: Any]
        let dialogID = plistString(metrics?["dialogId"]).lowercased()
        if dialogID.contains("delinquent") { return true }
        return false
    }

    /// Identifies Apple responses requiring interactive account/billing/first-time App Store
    /// setup in the system App Store (e.g., first-time iTunes Store review `5111`, billing/payment
    /// verification `2022`/`3002`/`5062`/`5304`, or a `buyProductFailure` `Goto` redirect to an
    /// Apple finance/account page other than `termsPage` and `CountryMismatch`).
    nonisolated static func isPurchaseStoreSetupAction(_ response: [String: Any]) -> Bool {
        let code = plistString(response["failureType"])
        if ["5111", "2022", "3002", "5062", "5304"].contains(code) {
            return true
        }
        let metrics = response["metrics"] as? [String: Any]
        let dialogID = plistString(metrics?["dialogId"]).lowercased()
        if !dialogID.isEmpty, dialogID != "mzcommerce.countrymismatch" {
            for keyword in ["terms", "billing", "payment", "accountreview", "firsttime", "review"] {
                if dialogID.contains(keyword) { return true }
            }
        }
        guard plistString(response["jingleDocType"]) == "buyProductFailure" else { return false }
        let dialog = response["dialog"] as? [String: Any]
        let actions: [[String: Any]?] = [
            response["action"] as? [String: Any],
            dialog?["okButtonAction"] as? [String: Any],
        ]
        for case let candidate? in actions {
            guard plistString(candidate["kind"]) == "Goto" else { continue }
            let rawURL = plistString(candidate["url"])
            guard let components = URLComponents(string: rawURL),
                  components.scheme?.lowercased() == "https",
                  let host = components.host?.lowercased(),
                  AppleAuthentication.isBuyHost(host) || host == "itunes.apple.com" || host == "apps.apple.com" || host == "finance-app.itunes.apple.com" else {
                continue
            }
            if components.percentEncodedPath == "/WebObjects/MZStore.woa/wa/resetAndRedirect" {
                continue
            }
            return true
        }
        return false
    }

    private func updateAccountStorefront(id: String, dsid: String,
                                         storeFront: String, fullStoreFront: String) -> AppleAccount? {
        guard let index = accounts.firstIndex(where: { $0.id == id && $0.dsid == dsid }) else { return nil }
        var updated = accounts
        updated[index].storeFront = storeFront
        updated[index].fullStoreFront = fullStoreFront
        accounts = updated
        try? KeychainStore.save(updated)
        return updated[index]
    }

    private func buyProductURL(for account: AppleAccount) -> URL {
        let activeCookie = liveCookies[account.id] ?? account.cookie
        let pod = commercePods[account.dsid] ?? CommercePurchaseHistory.pod(fromCookie: activeCookie) ?? ""
        if !pod.isEmpty, pod.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return URL(string: "https://p\(pod)-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/buyProduct")!
        }
        return URL(string: "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/buyProduct")!
    }

    nonisolated static func volumeStoreDownloadURL(pod: String) -> URL {
        let trimmed = pod.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return URL(string: "https://p\(trimmed)-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/volumeStoreDownloadProduct")!
        }
        return URL(string: "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/volumeStoreDownloadProduct")!
    }

    private func volumeStoreDownloadURL(for account: AppleAccount) -> URL {
        let activeCookie = liveCookies[account.id] ?? account.cookie
        let pod = commercePods[account.dsid] ?? CommercePurchaseHistory.pod(fromCookie: activeCookie) ?? ""
        return Self.volumeStoreDownloadURL(pod: pod)
    }

    /// Claims a free app's App Store license into the active account's Purchased history
    /// without starting an IPA/PKG download. Returns `true` when newly claimed, or `false`
    /// when the account already owned the app (`failureType == 5002`).
    func claimFreeLicense(appID: String, store: StoreContext, useCache: Bool) async throws -> Bool {
        guard let identifier = UInt64(appID), identifier > 0,
              appID.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw ToolError.message(AppText.text("App ID 只能包含数字"))
        }
        return try await SAPSigner.$userInitiated.withValue(true) {
            let account = try requireSignedInAccount()
            do {
                let outcome = try await acquireFreeAppOutcome(
                    appID,
                    account: account,
                    platform: store.platform,
                    selectedCountry: store.country,
                    useCache: useCache
                )
                return !outcome.alreadyOwned
            } catch AppleLoginError.verificationRequired where !account.password.isEmpty {
                try Task.checkCancellation()
                guard activeID == account.id else { throw ToolError.message(AppText.text("账号已切换，请重新执行下载")) }
                let refreshed = try await refresh(account, useCache: useCache)
                try Task.checkCancellation()
                guard activeID == account.id else { throw ToolError.message(AppText.text("账号已切换，请重新执行下载")) }
                let outcome = try await acquireFreeAppOutcome(
                    appID,
                    account: refreshed,
                    platform: store.platform,
                    selectedCountry: store.country,
                    useCache: useCache
                )
                return !outcome.alreadyOwned
            }
        }
    }

    /// `arcade` false first; an iOS app that Apple reports unavailable (2059)
    /// is retried as an Apple Arcade game, as ipatool does.
    @discardableResult
    private func acquireFreeApp(_ id: String, account: AppleAccount, arcade: Bool = false,
                                storefrontRecovered: Bool = false,
                                platform: AppPlatform = .iOS, selectedCountry: String? = nil,
                                useCache: Bool = true) async throws -> AppleAccount {
        try await acquireFreeAppOutcome(
            id, account: account, arcade: arcade,
            storefrontRecovered: storefrontRecovered,
            platform: platform, selectedCountry: selectedCountry,
            useCache: useCache
        ).account
    }

    private func acquireFreeAppOutcome(_ id: String, account: AppleAccount, arcade: Bool = false,
                                       storefrontRecovered: Bool = false,
                                       platform: AppPlatform = .iOS, selectedCountry: String? = nil,
                                       useCache: Bool = true) async throws -> (account: AppleAccount, alreadyOwned: Bool) {
        try Task.checkCancellation()
        guard activeID == account.id else { throw ToolError.message(AppText.text("账号已切换，请重新执行下载")) }
        let deviceID = guid
        let payload: [String: Any] = [
            "appExtVrsId": "0",
            "buyWithoutAuthorization": "true",
            "guid": deviceID,
            "hasAskedToFulfillPreorder": "true",
            "hasDoneAgeCheck": "true",
            "needDiv": "0",
            "origPage": "Software-\(id)",
            "origPageLocation": "Buy",
            "price": "0",
            "pricingParameters": arcade ? "GAME" : "STDQ",
            "productType": "C",
            "salableAdamId": id
        ]
        var headers = authHeaders(account)
        headers["Content-Type"] = "application/x-apple-plist"
        let endpoint = buyProductURL(for: account)
        let (raw, response) = try await storePlist(
            endpoint,
            body: HTTPClient.encodePlist(payload), headers: headers, guid: deviceID, useCache: useCache)
        if !storefrontRecovered,
           let correction = Self.purchaseStorefrontCorrection(
                raw,
                currentFullStoreFront: account.fullStoreFront,
                currentStoreFront: account.storeFront
           ) {
            let updatedAccount = updateAccountStorefront(
                id: account.id,
                dsid: account.dsid,
                storeFront: correction.storeFront,
                fullStoreFront: correction.fullStoreFront
            ) ?? AppleAccount(
                id: account.id, name: account.name, password: account.password,
                cookie: account.cookie, dsid: account.dsid, passwordToken: account.passwordToken,
                storeFront: correction.storeFront, fullStoreFront: correction.fullStoreFront,
                firstName: account.firstName, lastName: account.lastName
            )
            guard activeID == account.id else { throw ToolError.message(AppText.text("账号已切换，请重新执行下载")) }
            return try await acquireFreeAppOutcome(id, account: updatedAccount, arcade: arcade,
                                                   storefrontRecovered: true,
                                                   platform: platform, selectedCountry: selectedCountry,
                                                   useCache: useCache)
        }
        if Self.isPurchaseTermsAction(raw) {
            throw ToolError.message(AppText.text("Apple 需要您先同意最新的 App Store 条款与条件，请先在系统 App Store 中同意后再试。"))
        }
        if Self.isPurchaseDelinquentBillingAction(raw) {
            throw ToolError.message(AppText.text("此 Apple 账号存在未结清的账单或付款问题（代码 2021），Apple 暂时限制了应用获取。请先前往系统「设置 › Apple 账户 › 付款与配送」或系统 App Store 完成付款验证后再试。"))
        }
        if Self.isPurchaseStoreSetupAction(raw) {
            throw ToolError.message(AppText.text("Apple 需要您先在系统 App Store 中完成账号确认（如同意条款、完善付款信息或首次启用检查）。请先用该账号在系统 App Store 点击一次「获取」任意免费应用，完成后再回 iPadn 下载。"))
        }
        // A license acquisition can independently require a new trusted-device
        // approval, even when the previous download token was accepted.
        if AppleAuthError.requiresReauthentication(raw) {
            throw AppleAuthError.reauthenticationRequired
        }
        let failure = plistString(raw["failureType"])
        // The account already holds the license (ipatool): nothing to claim.
        if failure == "5002" { return (account, true) }
        if plistString(raw["customerMessage"]) == "Subscription Required" {
            throw ToolError.message(AppText.text("此应用属于 Apple Arcade，需要此账号订阅 Apple Arcade 后才能下载。"))
        }
        if failure == "2059" && !arcade {
            guard activeID == account.id else { throw ToolError.message(AppText.text("账号已切换，请重新执行下载")) }
            return try await acquireFreeAppOutcome(id, account: account, arcade: true,
                                                   storefrontRecovered: storefrontRecovered,
                                                   platform: platform, selectedCountry: selectedCountry,
                                                   useCache: useCache)
        }
        if Self.isSessionExpiredFailure(failure) ||
           plistString(raw["customerMessage"]) == "MZFinance.BadLogin.Configurator_message" {
            throw AppleLoginError.verificationRequired
        }
        if let regionalError = await diagnoseStorefrontFailure(failure, appID: id, platform: platform,
                                                               account: account, selectedCountry: selectedCountry) {
            throw regionalError
        }
        if let error = HTTPClient.appleFailure(raw) {
            throw error
        }
        let docType = plistString(raw["jingleDocType"])
        let statusCode = (raw["status"] as? NSNumber)?.intValue ?? 0
        guard docType == "purchaseSuccess", statusCode == 0 else {
            throw ToolError.message(AppText.text("未能获取免费应用许可，请先在 App Store 获取后重试"))
        }
        return (account, false)
    }

    private func diagnoseStorefrontFailure(_ code: String, appID: String, platform: AppPlatform,
                                           account: AppleAccount, selectedCountry: String?) async -> Error? {
        guard code == "2059" || code == "1010" else { return nil }
        let accountCountry = StoreService.country(forStorefront: account.storeFront)?.uppercased()
        let storeCountry = selectedCountry?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if let accountCountry, let storeCountry, !storeCountry.isEmpty, accountCountry != storeCountry {
            return AppleStorefrontDownloadError(
                reason: .accountRegionMismatch(accountRegion: accountCountry, storeRegion: storeCountry),
                targetCountry: storeCountry
            )
        }
        if let accountCountry,
           (try? await StoreService.platformApp(appID, store: StoreContext(country: accountCountry, platform: platform))) == nil {
            return AppleStorefrontDownloadError(
                reason: .appUnavailableInAccountRegion(accountRegion: accountCountry),
                targetCountry: nil
            )
        }
        if code == "1010", let accountCountry {
            return AppleStorefrontDownloadError(
                reason: .appUnavailableInAccountRegion(accountRegion: accountCountry),
                targetCountry: nil
            )
        }
        return AppleStorefrontDownloadError(
            reason: .temporarilyUnavailable(accountRegion: accountCountry),
            targetCountry: storeCountry
        )
    }

    func ownedApps(useCache: Bool) async throws -> [OwnedApp] {
        let account = try requireSignedInAccount()
        let base = "https://pd.itunes.apple.com/WebObjects/MZPurchaseDaap.woa/purchase"
        let query = "('com.apple.itunes.extended\\-media\\-kind:131072')"
        let headers = purchaseHeaders(account)
        let (login, _) = try await HTTPClient.shared.request(URL(string: base + "/login")!, method: "POST", headers: headers, appleRedirects: true)
        try DMAP.validate(login)
        guard let session = try DMAP.firstInteger(login, name: "mlid") else { throw ToolError.message(AppText.text("暂时无法同步购买记录，请稍后重试")) }
        let updateBody = Data("session-id=\(session)&revision-number=(null)&query=\(query)".utf8)
        var updateHeaders = headers
        updateHeaders["X-Apple-ActionSignature"] = try await signer.sign(updateBody, guid: guid, useCache: useCache)
        let (update, _) = try await HTTPClient.shared.request(URL(string: base + "/update")!, method: "POST", body: updateBody, headers: updateHeaders, appleRedirects: true)
        try DMAP.validate(update)
        guard let revision = try DMAP.firstInteger(update, name: "musr") else { throw ToolError.message(AppText.text("暂时无法同步购买记录，请稍后重试")) }
        let payload = DMAP.uint32("mstc", UInt32(Date().timeIntervalSince1970)) + DMAP.uint32("mlid", session) +
            DMAP.tag("mikd", Data([2])) + DMAP.uint32("musr", revision) + DMAP.uint32("mder", 0) +
            DMAP.string("mque", query) + DMAP.tag("aetl")
        let body = DMAP.tag("adsr", payload)
        var itemHeaders = purchaseHeaders(account)
        itemHeaders["Content-Type"] = "application/x-dmap-tagged"
        itemHeaders["X-Apple-ActionSignature"] = try await signer.sign(body, guid: guid, useCache: useCache)
        guard activeID == account.id else { throw ToolError.message(AppText.text("账号已切换，请重新加载购买记录")) }
        let (items, _) = try await HTTPClient.shared.request(URL(string: base + "/databases/\(revision)/items")!,
            method: "POST", body: body, headers: itemHeaders, appleRedirects: true)
        // Large accounts return megabytes of tags: parse off the main thread.
        return try await Task.detached(priority: .userInitiated) {
            try DMAP.validate(items)
            return try DMAP.ownedApps(items)
        }.value
    }

    struct CommerceHistoryResult: Sendable {
        let apps: [OwnedApp]
        let complete: Bool
    }

    /// Reads Apple's Commerce Purchase History (`/commerce/account/purchases`) year by year,
    /// returning historical, delisted, and sanctioned apps omitted by `MZPurchaseDaap`.
    func commercePurchaseHistory(
        sinceYear: Int,
        throughYear: Int? = nil,
        useCache: Bool = true,
        allowSessionRefresh: Bool = false,
        onYearProgress: (@Sendable (_ completedYears: Int, _ totalYears: Int) async -> Void)? = nil
    ) async throws -> CommerceHistoryResult {
        var account = try requireSignedInAccount()
        let currentYear = throughYear ?? Calendar(identifier: .gregorian).component(.year, from: Date())
        let startYear = max(2008, min(sinceYear, currentYear))
        let years = Array((startYear...currentYear).reversed())
        guard !years.isEmpty else { return CommerceHistoryResult(apps: [], complete: true) }

        var initialCookie = liveCookies[account.id] ?? account.cookie
        var initialPod = commercePods[account.dsid] ?? CommercePurchaseHistory.pod(fromCookie: initialCookie) ?? ""
        var storeFront = account.fullStoreFront.isEmpty ? account.storeFront : account.fullStoreFront
        var dsid = account.dsid
        var token = account.passwordToken
        var accountID = account.id

        // Run ONLY the initial page of the most recent year first so any 302 pod/cookie
        // handshake (`itspod` + `mzcprh=1`) or 401/403 refresh settles in ~1 round-trip
        // before fanning out remaining pages of the current year AND all older years in parallel.
        let firstYear = years[0]
        let firstPageFetch: CommerceFirstPageOutcome
        do {
            firstPageFetch = try await Self.fetchCommerceYearFirstPage(
                year: firstYear, pod: initialPod, cookie: initialCookie,
                dsid: dsid, storeFront: storeFront, passwordToken: token
            )
        } catch let status as HTTPStatusError where (status.code == 401 || status.code == 403) && allowSessionRefresh && !account.password.isEmpty {
            account = try await refresh(account, useCache: useCache)
            accountID = account.id
            initialCookie = liveCookies[account.id] ?? account.cookie
            initialPod = commercePods[account.dsid] ?? CommercePurchaseHistory.pod(fromCookie: initialCookie) ?? ""
            storeFront = account.fullStoreFront.isEmpty ? account.storeFront : account.fullStoreFront
            dsid = account.dsid
            token = account.passwordToken
            firstPageFetch = try await Self.fetchCommerceYearFirstPage(
                year: firstYear, pod: initialPod, cookie: initialCookie,
                dsid: dsid, storeFront: storeFront, passwordToken: token
            )
        }
        guard activeID == accountID else { throw ToolError.message(AppText.text("账号已切换，请重新加载购买记录")) }
        if !firstPageFetch.pod.isEmpty { commercePods[dsid] = firstPageFetch.pod }
        if firstPageFetch.cookie != initialCookie, !firstPageFetch.cookie.isEmpty {
            liveCookies[accountID] = firstPageFetch.cookie
        }

        var allApps = firstPageFetch.apps
        let firstYearNeedsMore = !firstPageFetch.isComplete && firstPageFetch.newInvoiceCount > 0
        var completed = firstYearNeedsMore ? 0 : 1
        if completed > 0 { await onYearProgress?(completed, years.count) }

        enum YearWork: Sendable {
            case continueYear(year: Int, seenOrderIDs: Set<String>)
            case fullYear(Int)
        }
        var workQueue: [YearWork] = []
        if firstYearNeedsMore {
            workQueue.append(.continueYear(year: firstYear, seenOrderIDs: firstPageFetch.seenOrderIDs))
        }
        for year in years.dropFirst() {
            workQueue.append(.fullYear(year))
        }

        var allComplete = true
        if !workQueue.isEmpty {
            let settledPod = firstPageFetch.pod.isEmpty ? initialPod : firstPageFetch.pod
            let settledCookie = firstPageFetch.cookie.isEmpty ? initialCookie : firstPageFetch.cookie
            let totalYears = years.count
            var latestPod = settledPod
            var latestCookie = settledCookie
            var failedYears = 0
            var lastYearError: Error?

            await withTaskGroup(of: Result<CommerceYearOutcome, Error>.self) { group in
                var nextIndex = 0
                let concurrency = min(6, workQueue.count)
                func enqueue(_ work: YearWork, pod: String, cookie: String) {
                    group.addTask {
                        do {
                            switch work {
                            case .continueYear(let year, let seen):
                                return .success(try await Self.fetchCommerceYearRemainingPages(
                                    year: year, seenOrderIDs: seen, pod: pod, cookie: cookie,
                                    dsid: dsid, storeFront: storeFront, passwordToken: token
                                ))
                            case .fullYear(let year):
                                return .success(try await Self.fetchCommerceYear(
                                    year: year, pod: pod, cookie: cookie,
                                    dsid: dsid, storeFront: storeFront, passwordToken: token
                                ))
                            }
                        } catch {
                            return .failure(error)
                        }
                    }
                }
                while nextIndex < concurrency {
                    enqueue(workQueue[nextIndex], pod: settledPod, cookie: settledCookie)
                    nextIndex += 1
                }
                while let result = await group.next() {
                    if Task.isCancelled || activeID != accountID {
                        group.cancelAll()
                        break
                    }
                    switch result {
                    case .success(let outcome):
                        allApps.append(contentsOf: outcome.apps)
                        if outcome.podChanged, !outcome.pod.isEmpty { latestPod = outcome.pod }
                        if outcome.cookieChanged, !outcome.cookie.isEmpty {
                            latestCookie = Self.mergedCookie(latestCookie, applyingChangesFrom: outcome.cookie, relativeTo: settledCookie)
                        }
                    case .failure(let error):
                        if error is CancellationError {
                            group.cancelAll()
                            break
                        }
                        failedYears += 1
                        lastYearError = error
                    }
                    completed += 1
                    await onYearProgress?(completed, totalYears)
                    if nextIndex < workQueue.count {
                        enqueue(workQueue[nextIndex], pod: latestPod, cookie: latestCookie)
                        nextIndex += 1
                    }
                }
            }
            try Task.checkCancellation()
            guard activeID == accountID else { throw ToolError.message(AppText.text("账号已切换，请重新加载购买记录")) }
            if failedYears == workQueue.count, allApps.isEmpty, let lastYearError {
                throw lastYearError
            }
            allComplete = (failedYears == 0)
            if !latestPod.isEmpty { commercePods[dsid] = latestPod }
            if latestCookie != initialCookie, !latestCookie.isEmpty {
                let currentLive = liveCookies[accountID] ?? initialCookie
                let mergedLive = Self.mergedCookie(currentLive, applyingChangesFrom: latestCookie, relativeTo: initialCookie)
                if mergedLive != currentLive {
                    liveCookies[accountID] = mergedLive
                }
            }
        }
        saveLiveCookies()
        return CommerceHistoryResult(apps: allApps, complete: allComplete)
    }

    private struct CommerceFirstPageOutcome: Sendable {
        let apps: [OwnedApp]
        let isComplete: Bool
        let newInvoiceCount: Int
        let seenOrderIDs: Set<String>
        let pod: String
        let cookie: String
    }

    private struct CommerceYearOutcome: Sendable {
        let apps: [OwnedApp]
        let pod: String
        let cookie: String
        let podChanged: Bool
        let cookieChanged: Bool
    }

    nonisolated private static func commerceURL(pod: String, page: Int?, range: String) -> URL? {
        let host = pod.isEmpty ? "buy.itunes.apple.com" : "p\(pod)-buy.itunes.apple.com"
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/commerce/account/purchases"
        var items = [
            URLQueryItem(name: "isDeepLink", value: "false"),
            URLQueryItem(name: "isJsonApiFormat", value: "true")
        ]
        if let page, page > 0 {
            items.append(URLQueryItem(name: "page", value: String(page)))
        }
        items.append(URLQueryItem(name: "range", value: range))
        components.queryItems = items
        return components.url
    }

    nonisolated private static func commerceHeaders(cookie: String, dsid: String, storeFront: String, passwordToken: String) -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": HTTPClient.userAgent,
            "Accept-Language": "en-us",
            "X-Dsid": dsid
        ]
        if !storeFront.isEmpty { headers["X-Apple-Store-Front"] = storeFront }
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        if !passwordToken.isEmpty { headers["X-Token"] = passwordToken }
        return headers
    }

    nonisolated private static func absorbResponseCookies(from response: HTTPURLResponse, into existing: String) -> String {
        guard let url = response.url else { return existing }
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields { fields[String(describing: key)] = String(describing: value) }
        let received = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !received.isEmpty else { return existing }
        return mergedCookie(existing, with: received)
    }

    nonisolated private static func capturePod(from response: HTTPURLResponse, current: String) -> String {
        if let headerPod = response.value(forHTTPHeaderField: "pod")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !headerPod.isEmpty, headerPod.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return headerPod
        }
        if let location = response.value(forHTTPHeaderField: "Location"),
           let url = URL(string: location, relativeTo: response.url)?.absoluteURL,
           let host = url.host,
           let parsed = CommercePurchaseHistory.pod(fromHost: host) {
            return parsed
        }
        if let host = response.url?.host, let parsed = CommercePurchaseHistory.pod(fromHost: host) {
            return parsed
        }
        return current
    }

    nonisolated private static func fetchCommercePage(
        year: Int, page: Int?, pod initialPod: String, cookie initialCookie: String,
        dsid: String, storeFront: String, passwordToken: String
    ) async throws -> (data: Data, pod: String, cookie: String) {
        let range = "\(year)-all"
        var pod = initialPod
        var cookie = initialCookie

        guard var currentURL = commerceURL(pod: pod, page: page, range: range) else {
            throw ToolError.message(AppText.text("链接无效"))
        }

        func sendOnce(_ url: URL) async throws -> (Data, HTTPURLResponse) {
            try await HTTPClient.shared.rawRequest(
                url, method: "GET",
                headers: commerceHeaders(cookie: cookie, dsid: dsid, storeFront: storeFront, passwordToken: passwordToken),
                timeoutInterval: 30
            )
        }

        func send(_ url: URL) async throws -> (Data, HTTPURLResponse) {
            var lastError: Error?
            for attempt in 0..<3 {
                try Task.checkCancellation()
                do {
                    let result = try await sendOnce(url)
                    let code = result.1.statusCode
                    if (code == 429 || (500...599).contains(code)), attempt < 2 {
                        try await Task.sleep(nanoseconds: UInt64(attempt == 0 ? 500_000_000 : 1_500_000_000))
                        continue
                    }
                    return result
                } catch {
                    if error is CancellationError || Task.isCancelled { throw error }
                    lastError = error
                    let nsCode = (error as NSError).code
                    let retryable = [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost,
                                     NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed].contains(nsCode)
                    guard retryable, attempt < 2 else { throw error }
                    try await Task.sleep(nanoseconds: UInt64(attempt == 0 ? 500_000_000 : 1_500_000_000))
                }
            }
            throw lastError ?? ToolError.message(AppText.text("网络连接失败，请稍后重试"))
        }

        var responsePair: (Data, HTTPURLResponse)
        do {
            responsePair = try await send(currentURL)
            if !pod.isEmpty && (responsePair.1.statusCode == 404 || (500...599).contains(responsePair.1.statusCode)),
               let fallback = commerceURL(pod: "", page: page, range: range) {
                currentURL = fallback
                responsePair = try await send(fallback)
            }
        } catch {
            guard !pod.isEmpty, !Task.isCancelled,
                  let fallback = commerceURL(pod: "", page: page, range: range) else { throw error }
            currentURL = fallback
            responsePair = try await send(fallback)
        }

        var (data, http) = responsePair
        cookie = absorbResponseCookies(from: http, into: cookie)
        pod = capturePod(from: http, current: pod)

        // Follow up to 4 302 hops verbatim so Apple's `mzcprh=1` + `itspod` handshake succeeds.
        for _ in 0..<4 where [301, 302, 303, 307, 308].contains(http.statusCode) {
            try Task.checkCancellation()
            guard let location = http.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: location, relativeTo: currentURL)?.absoluteURL,
                  next.scheme?.lowercased() == "https",
                  let host = next.host?.lowercased(),
                  next.user == nil, next.password == nil,
                  host == "itunes.apple.com" || host.hasSuffix(".itunes.apple.com") else {
                throw ToolError.message(AppText.text("服务器响应异常，请稍后重试"))
            }
            currentURL = next
            (data, http) = try await send(next)
            cookie = absorbResponseCookies(from: http, into: cookie)
            pod = capturePod(from: http, current: pod)
        }

        guard (200..<300).contains(http.statusCode) else {
            let cookieNames = cookie.split(separator: ";").compactMap { part -> String? in
                let trimmed = part.trimmingCharacters(in: .whitespaces)
                guard let eq = trimmed.firstIndex(of: "=") else { return nil }
                let rawName = String(trimmed[..<eq])
                if let dash = rawName.lastIndex(of: "-") {
                    let suffix = rawName[rawName.index(after: dash)...]
                    if suffix.count >= 5, suffix.allSatisfy({ $0.isASCII && $0.isNumber }) {
                        return String(rawName[...dash]) + "…" + String(suffix.suffix(4))
                    }
                }
                return rawName
            }.joined(separator: ",")
            throw HTTPStatusError(code: http.statusCode)
        }
        return (data, pod, cookie)
    }

    nonisolated private static func fetchCommerceYearFirstPage(
        year: Int, pod initialPod: String, cookie initialCookie: String,
        dsid: String, storeFront: String, passwordToken: String
    ) async throws -> CommerceFirstPageOutcome {
        var seenOrderIDs = Set<String>()
        let initial = try await fetchCommercePage(
            year: year, page: nil, pod: initialPod, cookie: initialCookie,
            dsid: dsid, storeFront: storeFront, passwordToken: passwordToken
        )
        let firstPage = try CommercePurchaseHistory.parsePage(initial.data, seenOrderIDs: &seenOrderIDs)
        return CommerceFirstPageOutcome(
            apps: firstPage.apps,
            isComplete: firstPage.isComplete,
            newInvoiceCount: firstPage.newInvoiceCount,
            seenOrderIDs: seenOrderIDs,
            pod: initial.pod,
            cookie: initial.cookie
        )
    }

    nonisolated private static func fetchCommerceYearRemainingPages(
        year: Int, seenOrderIDs initialSeen: Set<String>,
        pod initialPod: String, cookie initialCookie: String,
        dsid: String, storeFront: String, passwordToken: String
    ) async throws -> CommerceYearOutcome {
        var pod = initialPod
        var cookie = initialCookie
        var apps: [OwnedApp] = []
        var seenOrderIDs = initialSeen
        for page in 2...1000 {
            try Task.checkCancellation()
            let fetched = try await fetchCommercePage(
                year: year, page: page, pod: pod, cookie: cookie,
                dsid: dsid, storeFront: storeFront, passwordToken: passwordToken
            )
            pod = fetched.pod
            cookie = fetched.cookie
            let parsed = try CommercePurchaseHistory.parsePage(fetched.data, seenOrderIDs: &seenOrderIDs)
            apps.append(contentsOf: parsed.apps)
            if parsed.isComplete || parsed.newInvoiceCount == 0 { break }
        }
        return CommerceYearOutcome(
            apps: apps, pod: pod, cookie: cookie,
            podChanged: pod != initialPod, cookieChanged: cookie != initialCookie
        )
    }

    nonisolated private static func fetchCommerceYear(
        year: Int, pod initialPod: String, cookie initialCookie: String,
        dsid: String, storeFront: String, passwordToken: String
    ) async throws -> CommerceYearOutcome {
        let first = try await fetchCommerceYearFirstPage(
            year: year, pod: initialPod, cookie: initialCookie,
            dsid: dsid, storeFront: storeFront, passwordToken: passwordToken
        )
        guard !first.isComplete && first.newInvoiceCount > 0 else {
            return CommerceYearOutcome(
                apps: first.apps, pod: first.pod, cookie: first.cookie,
                podChanged: first.pod != initialPod, cookieChanged: first.cookie != initialCookie
            )
        }
        let rest = try await fetchCommerceYearRemainingPages(
            year: year, seenOrderIDs: first.seenOrderIDs, pod: first.pod, cookie: first.cookie,
            dsid: dsid, storeFront: storeFront, passwordToken: passwordToken
        )
        return CommerceYearOutcome(
            apps: first.apps + rest.apps, pod: rest.pod, cookie: rest.cookie,
            podChanged: rest.pod != initialPod, cookieChanged: rest.cookie != initialCookie
        )
    }

    private func storePlist(_ url: URL, body: Data, headers: [String: String], guid: String,
                            useCache: Bool) async throws -> ([String: Any], HTTPURLResponse) {
        let result = try await AppleAuthentication.withStoreProof(
            endpoint: url,
            baseHeaders: headers,
            loadProof: { try await self.signer.storeProofHeaders(guid: guid, useCache: useCache) },
            provisionProof: { challenge in
                try await self.signer.provisionStoreProof(challenge: challenge, guid: guid, useCache: useCache)
            },
            resetProof: { self.signer.resetStoreProof(guid: guid) },
            execute: { headerProvider in
                let initialHeaders = try await headerProvider(url)
                return try await HTTPClient.shared.plist(
                    url, body: body, headers: initialHeaders,
                    retryTransient: true,
                    refreshHeaders: headerProvider
                )
            }
        )
        absorbCookies(from: result.1, dsid: headers["X-Dsid"])
        if let dsid = headers["X-Dsid"], !dsid.isEmpty {
            let capturedPod = Self.capturePod(from: result.1, current: "")
            if !capturedPod.isEmpty { commercePods[dsid] = capturedPod }
        }
        return result
    }

    /// Apple refreshes the session cookies on store responses. Keeping only
    /// the ones from sign-in lets the session go stale, and Apple then asks
    /// to verify the account again for every app claimed.
    private func absorbCookies(from response: HTTPURLResponse, dsid: String?) {
        guard let dsid, !dsid.isEmpty, let url = response.url,
              let account = accounts.first(where: { $0.dsid == dsid }) else { return }
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields { fields[String(describing: key)] = String(describing: value) }
        let received = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !received.isEmpty else { return }
        let current = liveCookies[account.id] ?? account.cookie
        let merged = Self.mergedCookie(current, with: received)
        guard merged != current else { return }
        // Requests use the in-memory value at once. Saving republishes the
        // account list, so it is written at most once a minute.
        liveCookies[account.id] = merged
        guard Date().timeIntervalSince(cookiesSavedAt) > 60 else { return }
        saveLiveCookies()
    }

    /// Writes the session cookies kept in memory to the saved accounts.
    /// Best effort: requests already succeeded with them.
    func saveLiveCookies() {
        guard !liveCookies.isEmpty else { return }
        var updated = accounts
        for index in updated.indices { if let cookie = liveCookies[updated[index].id] { updated[index].cookie = cookie } }
        cookiesSavedAt = Date()
        guard (try? KeychainStore.save(updated)) != nil else { return }
        accounts = updated
        liveCookies.removeAll()
    }

    /// `existing` with `received` applied: new values replace old ones by
    /// name, expired or emptied cookies are dropped, order is kept.
    nonisolated static func mergedCookie(_ existing: String, with received: [HTTPCookie], now: Date = Date()) -> String {
        var names: [String] = []
        var values: [String: String] = [:]
        for part in existing.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            guard let equals = pair.firstIndex(of: "="), equals != pair.startIndex else { continue }
            let name = String(pair[..<equals])
            if values[name] == nil { names.append(name) }
            values[name] = String(pair[pair.index(after: equals)...])
        }
        for cookie in received {
            if cookie.value.isEmpty || (cookie.expiresDate.map { $0.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate } ?? false) {
                values[cookie.name] = nil
                names.removeAll { $0 == cookie.name }
            } else {
                if values[cookie.name] == nil { names.append(cookie.name) }
                values[cookie.name] = cookie.value
            }
        }
        return names.compactMap { name in values[name].map { "\(name)=\($0)" } }.joined(separator: "; ")
    }

    /// Applies only cookies that were added or updated in `updated` relative to `baseline`
    /// onto `existing`, so concurrent session cookie updates are never clobbered.
    nonisolated static func mergedCookie(_ existing: String, applyingChangesFrom updated: String, relativeTo baseline: String) -> String {
        func parsePairs(_ header: String) -> (names: [String], values: [String: String]) {
            var names: [String] = []
            var values: [String: String] = [:]
            for part in header.split(separator: ";") {
                let pair = part.trimmingCharacters(in: .whitespaces)
                guard let equals = pair.firstIndex(of: "="), equals != pair.startIndex else { continue }
                let name = String(pair[..<equals])
                if values[name] == nil { names.append(name) }
                values[name] = String(pair[pair.index(after: equals)...])
            }
            return (names, values)
        }
        var current = parsePairs(existing)
        let base = parsePairs(baseline).values
        let incoming = parsePairs(updated)
        for name in incoming.names {
            guard let newValue = incoming.values[name], newValue != base[name] else { continue }
            if current.values[name] == nil { current.names.append(name) }
            current.values[name] = newValue
        }
        return current.names.compactMap { name in current.values[name].map { "\(name)=\($0)" } }.joined(separator: "; ")
    }

    private func authHeaders(_ account: AppleAccount) -> [String: String] {
        var account = accounts.first { $0.id == account.id && $0.dsid == account.dsid } ?? account
        if let cookie = liveCookies[account.id] { account.cookie = cookie }
        var headers: [String: String] = [
            "Content-Type": "application/x-www-form-urlencoded",
            "X-Dsid": account.dsid,
            "iCloud-DSID": account.dsid
        ]
        if !account.cookie.isEmpty { headers["Cookie"] = account.cookie }
        let storeFront = account.fullStoreFront.isEmpty ? account.storeFront : account.fullStoreFront
        if !storeFront.isEmpty { headers["X-Apple-Store-Front"] = storeFront }
        if !account.passwordToken.isEmpty { headers["X-Token"] = account.passwordToken }
        return headers
    }
    private func purchaseHeaders(_ account: AppleAccount) -> [String: String] {
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        Self.formatterLock.lock()
        let dateString = Self.rfcDateFormatter.string(from: now)
        let isoString = Self.isoDateFormatter.string(from: now)
        Self.formatterLock.unlock()
        var headers = authHeaders(account)
        let storeFront = account.fullStoreFront.isEmpty ? account.storeFront : account.fullStoreFront
        var extra: [String: String] = [
            "Accept": "*/*", "Accept-Language": "en-us", "Client-Cloud-DAAP-Request-Reason": "5",
            "Client-Cloud-Purchase-Daap-Version": "1.1/Configurator-2.0", "Client-DAAP-Version": "3.12",
            "Date": dateString, "X-Apple-I-Client-Time": isoString,
            "X-Apple-I-Locale": "en_US", "X-Apple-I-TimeZone": "Local",
            "X-Apple-TZ": String(TimeZone.current.secondsFromGMT(for: now) / 60), "X-Guid": guid
        ]
        if !storeFront.isEmpty { extra["X-Apple-Store-Front"] = storeFront }
        if !account.passwordToken.isEmpty { extra["X-Token"] = account.passwordToken }
        headers.merge(extra, uniquingKeysWith: { _, new in new })
        return headers
    }
}


struct AppleStorefrontDownloadError: LocalizedError, Equatable {
    enum Reason: Equatable {
        case accountRegionMismatch(accountRegion: String, storeRegion: String)
        case appUnavailableInAccountRegion(accountRegion: String)
        case temporarilyUnavailable(accountRegion: String?)
    }

    let reason: Reason
    let targetCountry: String?

    var errorDescription: String? {
        switch reason {
        case .accountRegionMismatch(let accountRegion, let storeRegion):
            let accountLabel = StoreRegions.name(accountRegion)
            let storeLabel = StoreRegions.name(storeRegion)
            return AppText.text("账号地区（\(accountLabel)）与搜索地区（\(storeLabel)）不一致，请切换账号或搜索地区后再试。")
        case .appUnavailableInAccountRegion(let accountRegion):
            let accountLabel = StoreRegions.name(accountRegion)
            return AppText.text("此应用在账号地区（\(accountLabel)）不可用，请更换对应地区账号后再试。")
        case .temporarilyUnavailable:
            return AppText.text("该应用暂时无法下载，请稍后再试或切换对应地区账号。")
        }
    }
}

struct ArcadeDownloadDenied: LocalizedError {
    var errorDescription: String? {
        AppText.text("Apple 未返回此 Arcade 游戏的下载信息（403），具体原因未知。")
    }
}

enum AppleLicenseError: LocalizedError {
    case notOwned
    var errorDescription: String? {
        AppText.text("此账号还没有获取这个应用。先获取一次，之后就能查看完整版本列表。")
    }
}

enum AppleAuthError: LocalizedError {
    case reauthenticationRequired
    static func requiresReauthentication(_ response: [String: Any]) -> Bool {
        plistString(response["failureType"]) == "2002"
            || plistString(response["customerMessage"]).trimmingCharacters(in: .whitespacesAndNewlines) == "Your password has changed."
    }
    var errorDescription: String? {
        AppText.text("Apple 账号需要重新登录。请输入当前密码，并根据 Apple 的提示完成验证。")
    }
}

enum AppleLoginError: LocalizedError {
    case verificationRequired, verificationRejected
    var errorDescription: String? {
        switch self {
        case .verificationRequired: return AppText.text("请在受信任设备上允许登录，然后输入收到的 6 位验证码。")
        case .verificationRejected: return AppText.text("Apple 未接受本次验证。请检查账号密码，并输入最新的 6 位验证码后重试。")
        }
    }
}

enum AppleLoginResponse {
    static func body(email: String, password: String, code: String, guid: String) throws -> Data {
        try HTTPClient.encodePlist(["appleId": email, "attempt": code.isEmpty ? "1" : "2",
            "guid": guid, "password": password + code, "rmp": "0", "why": "signIn"])
    }

    /// Phone-number Apple Accounts in mainland China and India sign in only
    /// when the request names their store (ipatool). The Apple ID itself is
    /// sent unchanged.
    static func phoneNumberStorefront(_ appleID: String) -> String? {
        var number = appleID.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "-", with: "")
        var international = false
        if number.hasPrefix("+") { international = true; number.removeFirst() }
        else if number.hasPrefix("00") { international = true; number.removeFirst(2) }
        guard !number.isEmpty, number.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        let china = "143465", india = "143467"
        // Check the full length before removing a country code: a local
        // Indian number can itself start with 91.
        if number.count == 13 && number.hasPrefix("861") { return china }
        if number.count == 12 && number.hasPrefix("91") { number.removeFirst(2) }
        else if international { return nil }
        if number.count == 11 && number.hasPrefix("1") { return china }
        // India also allows a trunk 0 in national numbers.
        if !international && number.count == 11 && number.hasPrefix("0") { number.removeFirst() }
        if number.count == 10, let first = number.first, ("6"..."9").contains(first) { return india }
        return nil
    }

    static func failure(_ response: [String: Any], submittedCode: Bool) -> Error? {
        if let failure = HTTPClient.appleFailure(response) { return failure }
        let message = plistString(response["customerMessage"])
        if message == "MZFinance.BadLogin.Configurator_message" {
            return submittedCode ? AppleLoginError.verificationRejected : AppleLoginError.verificationRequired
        }
        if message.hasPrefix("AMD-Action") {
            return ToolError.message(AppText.text("设备验证未完成，请稍后重试。"))
        }
        if let info = response["accountInfo"] as? [String: Any], !plistString(info["appleId"]).isEmpty { return nil }
        if message.isEmpty, !plistString(response["passwordToken"]).isEmpty { return nil }
        if message.hasPrefix("MZ") { return ToolError.message(AppText.text("Apple 暂时无法完成登录，请稍后重试。")) }
        return ToolError.message(message.isEmpty ? AppText.text("Apple 未返回登录信息，请检查账号后重试。") : message)
    }
}

#if DEBUG
extension AppleService {
    func prepareAccountPreview() {
        accountStorageError = nil
        accounts = [AppleAccount(id: "demo@example.com", name: PreviewData.chinese ? "示例账号" : "Alex Morgan", password: "", cookie: "", dsid: "100000001", passwordToken: "preview-session", storeFront: "", fullStoreFront: ""), AppleAccount(id: "second@example.com", name: PreviewData.chinese ? "另一个账号" : "Sam Lee", password: "", cookie: "", dsid: "100000002", passwordToken: "preview-session", storeFront: "", fullStoreFront: "")]
        activeID = accounts.first?.id
    }
}
#endif

/// ipatool's ent/download serial: a fixed prefix plus the last four bytes
/// of the six-byte GUID. (Extracted from upstream MacPackageOffer; Mac PKG
/// support itself remains removed.)
enum DownloadSerial {
    static func serialNumber(guid: String) -> String? {
        guard guid.count == 12, guid.allSatisfy(\.isHexDigit) else { return nil }
        var bytes: [UInt8] = [0x54, 0xc8, 0xb0, 0xa9, 0x88]
        var index = guid.index(guid.startIndex, offsetBy: 4)
        while index < guid.endIndex {
            let next = guid.index(index, offsetBy: 2)
            guard let value = UInt8(guid[index..<next], radix: 16) else { return nil }
            bytes.append(value)
            index = next
        }
        return Data(bytes).base64EncodedString()
    }
}

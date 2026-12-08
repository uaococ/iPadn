import Foundation

private func fail(_ msg: String) -> Never {
    fputs("[FAIL] \(msg)\n", stderr)
    exit(1)
}

private func check(_ cond: Bool, _ msg: String) {
    if !cond { fail(msg) }
}

private func makeSyntheticModel(userID: UInt32, keyIndex: UInt32, seed: UInt8) -> Data {
    var bytes = [UInt8](repeating: 0, count: FairPlayEnrollmentModel.expectedByteCount)
    // Magic "FPSENR2\0"
    for (i, b) in FairPlayEnrollmentModel.magic.enumerated() { bytes[i] = b }
    // Version = 2 (LE)
    bytes[8] = 2
    // Length = 4184 (LE)
    let len = UInt32(FairPlayEnrollmentModel.expectedByteCount)
    bytes[12] = UInt8(truncatingIfNeeded: len)
    bytes[13] = UInt8(truncatingIfNeeded: len >> 8)
    bytes[14] = UInt8(truncatingIfNeeded: len >> 16)
    bytes[15] = UInt8(truncatingIfNeeded: len >> 24)
    // Identity [16..<48]
    for i in 0..<32 { bytes[16 + i] = seed &+ UInt8(i) }
    // UserID [48..<52] LE
    bytes[48] = UInt8(truncatingIfNeeded: userID)
    bytes[49] = UInt8(truncatingIfNeeded: userID >> 8)
    bytes[50] = UInt8(truncatingIfNeeded: userID >> 16)
    bytes[51] = UInt8(truncatingIfNeeded: userID >> 24)
    // KeyIndex [52..<56] LE
    bytes[52] = UInt8(truncatingIfNeeded: keyIndex)
    bytes[53] = UInt8(truncatingIfNeeded: keyIndex >> 8)
    bytes[54] = UInt8(truncatingIfNeeded: keyIndex >> 16)
    bytes[55] = UInt8(truncatingIfNeeded: keyIndex >> 24)
    // AES key [56..<72]
    for i in 0..<16 { bytes[56 + i] = (seed &* 7) &+ UInt8(truncatingIfNeeded: i * 11) }
    // Whitening [72..<88]
    for i in 0..<16 { bytes[72 + i] = (seed &* 13) ^ UInt8(truncatingIfNeeded: i * 17) }
    // 16 bijective S-box permutations [88..<4184]
    for table in 0..<16 {
        let base = 88 + table * 256
        let step = UInt8(truncatingIfNeeded: table * 2 + 1) // odd => gcd(step, 256) == 1 => bijection
        let offset = seed &+ UInt8(truncatingIfNeeded: table * 29)
        for j in 0..<256 {
            let mapped = (UInt8(truncatingIfNeeded: j) &* step) &+ offset
            bytes[base + j] = mapped
        }
    }
    return Data(bytes)
}

@main
struct SINFTransferChecks {
    static func main() {
        // 1. Model validation checks
        let modelAData = makeSyntheticModel(userID: 0xD92111AA, keyIndex: 2, seed: 0x3A)
        let modelBData = makeSyntheticModel(userID: 0x020A6452, keyIndex: 8, seed: 0x7F)
        guard let modelA = try? FairPlayEnrollmentModel(data: modelAData),
              let modelB = try? FairPlayEnrollmentModel(data: modelBData) else {
            fail("valid synthetic models failed to parse")
        }
        check(modelA.userID == 0xD92111AA && modelA.keyIndex == 2, "modelA selector parsed wrong")
        check(modelB.userID == 0x020A6452 && modelB.keyIndex == 8, "modelB selector parsed wrong")

        // Verify bijective encode/decode round-trip
        for i in 0..<64 {
            let v = UInt8((i * 37 + 19) & 0xFF)
            let enc = modelA.encodeByte(v, at: i)
            let dec = modelA.decodeByte(enc, at: i)
            check(dec == v, "S-box encode/decode mismatch at index \(i)")
        }

        // Reject bad size
        do {
            _ = try FairPlayEnrollmentModel(data: Data([1, 2, 3]))
            fail("expected invalidSize rejection")
        } catch FairPlayEnrollmentModel.ValidationError.invalidSize(3) {
            // ok
        } catch {
            fail("unexpected error for invalidSize: \(error)")
        }

        // Reject non-bijective S-box
        var badPerm = modelAData
        badPerm[88] = badPerm[89]
        do {
            _ = try FairPlayEnrollmentModel(data: badPerm)
            fail("expected invalidPermutation rejection")
        } catch FairPlayEnrollmentModel.ValidationError.invalidPermutation(0) {
            // ok
        } catch {
            fail("unexpected error for bad permutation: \(error)")
        }

        // 2. Synthesize a valid SINF for Model A, extract, rewrap to Model B, and verify round-trip
        let appKey: [UInt8] = [0x10,0x21,0x32,0x43,0x54,0x65,0x76,0x87,0x98,0xA9,0xBA,0xCB,0xDC,0xED,0xFE,0x0F]
        let privIV: [UInt8] = [0xAA,0xBB,0xCC,0xDD,0x11,0x22,0x33,0x44,0x55,0x66,0x77,0x88,0x99,0x00,0x12,0x34]
        let rights = SINFRights(
            veID: 127369343, plat: 0, aver: 0x01010100,
            sing: 1, song: 0x81B93D78, tool: 0x50363131,
            medi: 128, mode: 0
        )
        let tail: [UInt8] = [0x68, 0x69, 0x33, 0x32, 0x00, 0x00, 0x00, 0x04] // hi32 = 4
        let logicalHash = FairPlayCrypto.sha256Hex(SINFTransferCore.logicalKey(fromInnerKey: appKey))
        let originalMeta = SINFApplicationMetadata(
            rights: rights,
            rightsTail: tail,
            contentKey: appKey,
            privateIV: privIV,
            format: SINFApplicationMetadata.expectedFormat,
            scheme: SINFApplicationMetadata.expectedScheme,
            logicalKeySHA256: logicalHash
        )

        guard let sinfA = try? SINFTransferCore.synthesizeSINF(metadata: originalMeta, destination: modelA) else {
            fail("synthesizeSINF for modelA failed")
        }
        check(sinfA.count == 1032, "expected 1032-byte SINF, got \(sinfA.count)")

        guard let selA = try? SINFTransferCore.parseSelector(sinf: sinfA) else {
            fail("parseSelector failed on sinfA")
        }
        check(selA == SINFSelector(userID: 0xD92111AA, keyIndex: 2), "selA mismatch")

        // Transfer A -> B
        guard let sinfB = try? SINFTransferCore.rewrapSINF(sourceSINF: sinfA, sourceModel: modelA, destinationModel: modelB) else {
            fail("rewrapSINF A->B failed")
        }
        check(sinfB.count == 1032, "expected 1032-byte destination SINF, got \(sinfB.count)")

        guard let selB = try? SINFTransferCore.parseSelector(sinf: sinfB) else {
            fail("parseSelector failed on sinfB")
        }
        check(selB == SINFSelector(userID: 0x020A6452, keyIndex: 8), "selB mismatch")

        guard let extractedB = try? SINFTransferCore.extractMetadata(sinf: sinfB, model: modelB) else {
            fail("extractMetadata with modelB failed")
        }
        check(extractedB.contentKey == appKey, "contentKey changed across transfer")
        check(extractedB.privateIV == privIV, "privateIV changed across transfer")
        check(extractedB.rights == rights, "rights changed across transfer")
        check(extractedB.rightsTail == tail, "rightsTail changed across transfer")
        check(extractedB.logicalKeySHA256 == logicalHash, "logicalKeySHA256 changed across transfer")

        // 3. Wrong model selector must fail cleanly
        do {
            _ = try SINFTransferCore.extractMetadata(sinf: sinfB, model: modelA)
            fail("expected modelSelectorMismatch when extracting sinfB with modelA")
        } catch SINFTransferCore.Failure.modelSelectorMismatch {
            // ok
        } catch {
            fail("unexpected error for selector mismatch: \(error)")
        }

        // 4. Same selector with wrong AES key must fail privateRecordHeader validation
        let wrongKeyModelBData = makeSyntheticModel(userID: 0x020A6452, keyIndex: 8, seed: 0x99)
        let wrongKeyModelB = try! FairPlayEnrollmentModel(data: wrongKeyModelBData)
        do {
            _ = try SINFTransferCore.extractMetadata(sinf: sinfB, model: wrongKeyModelB)
            fail("expected invalidPrivateHeader when AES key is wrong")
        } catch SINFTransferCore.Failure.invalidPrivateHeader {
            // ok
        } catch {
            fail("unexpected error for wrong key: \(error)")
        }

        // 5. Same model A -> A must reject
        do {
            _ = try SINFTransferCore.rewrapSINF(sourceSINF: sinfA, sourceModel: modelA, destinationModel: modelA)
            fail("expected sameAccountModel rejection")
        } catch SINFTransferCore.Failure.sameAccountModel {
            // ok
        } catch {
            fail("unexpected error for sameAccountModel: \(error)")
        }

        // 6. Test 88-byte rights (16-byte tail, trailer == 0) too
        let tail16 = tail + [0x74, 0x61, 0x69, 0x6C, 0x00, 0x00, 0x00, 0x01]
        let meta88 = SINFApplicationMetadata(
            rights: rights, rightsTail: tail16, contentKey: appKey, privateIV: privIV,
            format: SINFApplicationMetadata.expectedFormat, scheme: SINFApplicationMetadata.expectedScheme,
            logicalKeySHA256: logicalHash
        )
        guard let sinf88A = try? SINFTransferCore.synthesizeSINF(metadata: meta88, destination: modelA),
              let sinf88B = try? SINFTransferCore.rewrapSINF(sourceSINF: sinf88A, sourceModel: modelA, destinationModel: modelB),
              let extracted88B = try? SINFTransferCore.extractMetadata(sinf: sinf88B, model: modelB) else {
            fail("88-byte rights round-trip failed")
        }
        check(extracted88B.rightsTail == tail16 && extracted88B.contentKey == appKey, "88-byte rights mismatch")

        print("PASS: All SINF enrollment model & round-trip transfer checks passed!")
    }
}

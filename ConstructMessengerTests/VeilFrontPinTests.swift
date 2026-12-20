//
//  VeilFrontPinTests.swift
//  ConstructMessengerTests
//
//  A front is known by the hash of its public key, whatever the key's type. 2026-12-20: a front set up
//  again got a P-384 key, the check knew P-256 only, and the iPhone read its own front as a forged one
//  while the Redmi went through it. The core reads the key now (`checkFrontKey`). The certificates are `openssl req -x509`, the pins
//  `openssl x509 -pubkey | openssl pkey -pubin -outform der | shasum -a 256`.
//

import XCTest
@testable import Construct_Messenger

final class VeilFrontPinTests: XCTestCase {

    func testTheKeyIsReadWhateverItsType() throws {
        for (name, certificate, pin) in Self.fronts {
            let der = try XCTUnwrap(Data(base64Encoded: certificate, options: .ignoreUnknownCharacters), name)
            XCTAssertEqual(checkFrontKey(certificate: der, pin: pin), .pinned, name)
            XCTAssertEqual(checkFrontKey(certificate: der, pin: pin.uppercased()), .pinned, name)
            XCTAssertNotEqual(checkFrontKey(certificate: der, pin: String(pin.reversed())), .pinned, name)
        }
    }

    /// A certificate comes from whoever answers: cut anywhere before the key ends, it is no key and
    /// no crash.
    func testACutCertificateIsNoKey() throws {
        let der = try XCTUnwrap(Data(base64Encoded: Self.fronts[0].1, options: .ignoreUnknownCharacters))
        for length in 0..<der.count {
            XCTAssertNotEqual(checkFrontKey(certificate: der.prefix(length), pin: Self.fronts[0].2), .pinned, "\(length)")
        }
    }

    private static let fronts: [(String, String, String)] = [
        ("P-256", """
        MIIBYDCCAQagAwIBAgIUapTSxgO6HKFbEPjZgRtTNW6NcTcwCgYIKoZIzj0EAwIwFTETMBEGA1UEAwwKZnJvbnQudGVzdDAgFw0yNjEyMjAxMT
        M0MzRaGA8yMTI2MTEyNjExMzQzNFowFTETMBEGA1UEAwwKZnJvbnQudGVzdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABHSosuHT1IUpUsc+
        EUlmLF9TJew2rv+aEoZ1Gl6xhD7FvJG9m4kVoUMXOJfC2/eyhZFgsZHDZn/faPAIlb4kGtWjMjAwMB0GA1UdDgQWBBR6jIb6qwhLYgl8dE/ewB
        0j/ZIvvTAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0gAMEUCIEiExVWF3zihGB1LEJ3dNeXnITupAOLqa8+YVaBzessZAiEArzBMW74R
        arOx/iyQyQ+9i+8IobJzorei+ZQlZK+k4j0=
        """, "d1d0396bee80b96599073d6dba618b1d9c8ba5563b17eee0165fb92e921a7a8c"),
        ("P-384", """
        MIIBnTCCASOgAwIBAgIUSrIs0ylVdpitVAAJNsv7uAE4eoAwCgYIKoZIzj0EAwIwFTETMBEGA1UEAwwKZnJvbnQudGVzdDAgFw0yNjEyMjAxMT
        M0MzRaGA8yMTI2MTEyNjExMzQzNFowFTETMBEGA1UEAwwKZnJvbnQudGVzdDB2MBAGByqGSM49AgEGBSuBBAAiA2IABNGHJrV02oCn8EAEuz7o
        H0zmdetquc1dziaXGihemJ9a5Y+vOy6w81BZEHQHMhZz+7j/W3e6u4UvkqrDFSUrkSNP6RuHGl8zXBf7gRA9RvKl5snfzJ/8PUQLCWaaAKD0F6
        MyMDAwHQYDVR0OBBYEFM/uh6QEX/zZSTGWkzRqpknvwghPMA8GA1UdEwEB/wQFMAMBAf8wCgYIKoZIzj0EAwIDaAAwZQIxAJ2eLqH0xIGYKoRF
        uNdDoVwBJxfaAyRgnxmThX6hEv5wAYphkUmNLt4pwGzz10XBugIwSuLKKjzSkOHE3KnOati/LpMauddkOH/mTBHCJgLzpk3ZBKOKkhAcHS3/uu
        T5H2+j
        """, "c970901c2139f9d996343a6683a0f9ee74f889863cb9ff0d26baaa752a161908"),
        ("RSA 2048", """
        MIIC7DCCAdSgAwIBAgIUNsYlxv9de3Sg7cvBYBkJ7GNbb+AwDQYJKoZIhvcNAQELBQAwFTETMBEGA1UEAwwKZnJvbnQudGVzdDAgFw0yNjEyMj
        AxMTM0MzRaGA8yMTI2MTEyNjExMzQzNFowFTETMBEGA1UEAwwKZnJvbnQudGVzdDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBANHU
        qLSJkplsNI7pDMWOFkfUMDDJ9DdiQTzcpTP/UGPIBepPVF20+xRBT364wOLwL/6CSyGzFXKnHdN2dDEV+TrCGsOoJlFxL/zlJjH9Tq4bDSq5sL
        dvKmibupLv4+Cot5eSmeFHgPyu0brjUxvjXRPwt17CIw7v48P7ByBmRzCXTLjrtfqmnoht+ouwJZ4hYgPSngPp+5j1wSjK053q+GHnaVtm60u4
        lTBXPO4da6AVCKaKuBy0en3eX6v0+LQHKehrJOZ7EfBvn01opIVuZOzoMjtUWj8niaNcPpaU16DJqDKn4p+QRVw9Q2vNGRZUo7WOZstEAggO0p
        e/GbRGMo8CAwEAAaMyMDAwHQYDVR0OBBYEFBcAKLcfF5nEzpqHYQzmvLr+sbusMA8GA1UdEwEB/wQFMAMBAf8wDQYJKoZIhvcNAQELBQADggEB
        ABAwNXWoFi4wKbdZN8h7IUns5zsf2pNwmAdhr2N3OdOXH/vEykzjyPcThrAnVggWPyhxBi8Cify5+ncvMg5iKT1fOto9CW1dN676txOYEx2tSX
        2MhJu2bMWhyec8SuzKDgAzEW36nGlfpFzaGE0bK29i7yz/9Cg39BnHdFGESlMyBPa6Oelu97nHa5UD88kcCsiXV14R+4uw/U9wtsUV/GpIC7Sj
        wmR4AxfvyHJMc6rWyPEr9zG7UhOat5hNx/BywpS61LnphzKRhmHpg/+7YhUqElps+v8wSz3lU1iPBJtBTY3Divc+oC+inGmRB76keWXsvLLrGY
        eQe1efUTqZ1VU=
        """, "880be29648e242125481e2a1b2f1d16ab14d259594ef827aff5eec68eb7b4b00")
    ]
}

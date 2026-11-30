import Foundation
import WebKit

@main struct MediaCaptureOriginTests {
    static func main() {
        do { try run() }
        catch { reportTestFailure(error) }
    }

    private static func run() throws {
        let frameOrigin = "https://camera-frame.example"
        let otherOrigin = "https://microphone-frame.example"
        var origins = MediaCaptureOrigins()
        origins.record(frameOrigin, type: .camera, decision: .prompt)
        try require(origins.containsCamera(frameOrigin) && !origins.containsMicrophone(frameOrigin),
                    "An Ask request from a frame must retain its origin for camera revocation only")
        origins.record(otherOrigin, type: .microphone, decision: .grant)
        try require(origins.containsMicrophone(otherOrigin) && !origins.containsCamera(otherOrigin),
                    "A granted microphone request must remain independent from other frames' camera requests")
        origins.revokeCamera(frameOrigin)
        try require(origins.mustStopCamera && !origins.mustStopMicrophone,
                    "Revocation after an Ask request must also stop a late-starting stream without stopping the other device")
        origins.record(frameOrigin, type: .camera, decision: .deny)
        origins.record(otherOrigin, type: .camera, decision: .grant)
        try require(origins.mustStopCamera,
                    "A denied retry or another frame's request cannot clear a pending origin revocation")
        origins.record(frameOrigin, type: .camera, decision: .prompt)
        try require(!origins.mustStopCamera,
                    "A fresh permitted request from the same origin can ask again after a user changes its setting")
        try require(!origins.containsCamera("http://camera-frame.example") &&
                    !origins.containsCamera("https://camera-frame.example:8443"),
                    "Recorded origins must preserve protocol and effective port boundaries")

        let combinedOrigin = "https://combined-frame.example"
        origins.record(combinedOrigin, type: .cameraAndMicrophone, decision: .grant)
        try require(origins.containsCamera(combinedOrigin) && origins.containsMicrophone(combinedOrigin),
                    "A combined granted request must retain the requesting origin for both devices")
        var denied = MediaCaptureOrigins()
        for index in 0..<200 {
            denied.record("https://denied-\(index).example", type: .cameraAndMicrophone, decision: .deny)
        }
        try require(!denied.containsCamera("https://denied-0.example") &&
                    !denied.containsMicrophone("https://denied-199.example") &&
                    !denied.containsCamera(frameOrigin),
                    "Denied requests must neither retain origins nor exhaust the bounded tracker")

        var bounded = MediaCaptureOrigins()
        for index in 0..<128 {
            bounded.record("https://camera-\(index).example", type: .camera, decision: .prompt)
        }
        try require(bounded.containsCamera("https://camera-0.example") &&
                    bounded.containsCamera("https://camera-127.example") &&
                    !bounded.containsCamera("https://unrequested.example"),
                    "The bounded tracker must retain its full set without broadening revocation before overflow")
        bounded.record("https://camera-overflow.example", type: .camera, decision: .grant)
        try require(bounded.containsCamera("https://camera-overflow.example") &&
                    bounded.containsCamera("https://unrequested.example") &&
                    !bounded.containsMicrophone("https://unrequested.example"),
                    "Overflow must conservatively preserve camera revocation without broadening microphone revocation")
        bounded.revokeCamera("https://camera-overflow.example")
        try require(bounded.mustStopCamera && !bounded.mustStopMicrophone,
                    "An overflowed requesting origin must still stop late camera capture")
        bounded = MediaCaptureOrigins()
        try require(!bounded.containsCamera("https://camera-0.example") &&
                    !bounded.containsCamera("https://unrequested.example") && !bounded.mustStopCamera,
                    "Replacing the document tracker must clear origins and overflow state")
        print("PASS: per-frame Ask/grant media origins, independent devices, denied requests and bounded revocation tracking")
    }
}

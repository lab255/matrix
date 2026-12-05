import AVFoundation
import CoreMediaIO

func fourcc(_ c: FourCharCode) -> String {
    let b = [UInt8((c >> 24) & 0xff), UInt8((c >> 16) & 0xff), UInt8((c >> 8) & 0xff), UInt8(c & 0xff)]
    return String(bytes: b, encoding: .ascii) ?? "\(c)"
}

let session = AVCaptureDevice.DiscoverySession(
    deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera, .deskViewCamera],
    mediaType: nil, position: .unspecified)
print("camera auth status: \(AVCaptureDevice.authorizationStatus(for: .video).rawValue) (0=notDetermined 1=restricted 2=denied 3=authorized)")
for d in session.devices {
    print("== \(d.localizedName) | model=\(d.modelID) | mfr=\(d.manufacturer) | uid=\(d.uniqueID) | type=\(d.deviceType.rawValue) | transport=\(fourcc(FourCharCode(d.transportType)))")
    print("   video=\(d.hasMediaType(.video)) audio=\(d.hasMediaType(.audio)) muxed=\(d.hasMediaType(.muxed)) connected=\(d.isConnected) suspended=\(d.isSuspended)")
    for f in d.formats {
        let desc = f.formatDescription
        let dim = CMVideoFormatDescriptionGetDimensions(desc)
        let sub = fourcc(CMFormatDescriptionGetMediaSubType(desc))
        let rates = f.videoSupportedFrameRateRanges.map { String(format: "%.2f-%.2f", $0.minFrameRate, $0.maxFrameRate) }.joined(separator: ",")
        print("   \(sub) \(dim.width)x\(dim.height) fps[\(rates)]")
    }
}
let audio = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
for d in audio.devices { print("audio: \(d.localizedName) | \(d.uniqueID)") }

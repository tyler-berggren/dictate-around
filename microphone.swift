// Stream mono PCM from the selected Core Audio device. Diagnostics contain timing only.
import AVFoundation
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

final class Receiver: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    var previousEnd: CMTime?
    let diagnose = CommandLine.arguments.contains("--timing")

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { fail("Missing PCM buffer") }
        let length = CMBlockBufferGetDataLength(block)
        var bytes = Data(count: length)
        let status = bytes.withUnsafeMutableBytes { memory in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length,
                                       destination: memory.baseAddress!)
        }
        guard status == noErr else { fail("Could not read PCM buffer") }
        if diagnose {
            let start = CMSampleBufferGetPresentationTimeStamp(buffer)
            let gap = previousEnd.map { CMTimeSubtract(start, $0).seconds } ?? 0
            previousEnd = CMTimeAdd(start, CMTime(value: Int64(length / 2), timescale: 16000))
            FileHandle.standardError.write(Data("\(length / 2) \(gap)\n".utf8))
        }
        FileHandle.standardOutput.write(bytes)
    }
}

guard CommandLine.arguments.count >= 2,
      let device = AVCaptureDevice.devices(for: .audio).first(where: {
          $0.localizedName == CommandLine.arguments[1]
      }) else { fail("Selected microphone unavailable") }
let session = AVCaptureSession()
let input = try AVCaptureDeviceInput(device: device)
guard session.canAddInput(input) else { fail("Cannot open microphone") }
session.addInput(input)
let output = AVCaptureAudioDataOutput()
output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
let receiver = Receiver()
output.setSampleBufferDelegate(receiver, queue: DispatchQueue(label: "dictate-around.microphone"))
guard session.canAddOutput(output) else { fail("Cannot attach PCM output") }
session.addOutput(output)
session.startRunning()
RunLoop.main.run()

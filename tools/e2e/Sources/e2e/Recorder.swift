import Foundation

/// Logs POST bodies and responses (excluding headers/keys) to MARGINALIA_RECORD.
final class Recorder: URLProtocol, URLSessionDataDelegate, @unchecked Sendable {
    static let folder = ProcessInfo.processInfo.environment["MARGINALIA_RECORD"].map { URL(filePath: $0, directoryHint: .isDirectory) }
    private var inner: URLSession?
    private var received = Data(), sent = Data(), began = Date.now

    static func session(_ base: URLSessionConfiguration) -> URLSession {
        if folder != nil { base.protocolClasses = [Recorder.self] }
        return URLSession(configuration: base)
    }
    override class func canInit(with request: URLRequest) -> Bool { request.httpMethod == "POST" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var copy = request
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { sent.append(contentsOf: buffer[..<n]) }
        } else { sent = request.httpBody ?? Data() }
        copy.httpBody = sent
        inner = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        inner?.dataTask(with: copy).resume()
    }
    override func stopLoading() { inner?.invalidateAndCancel() }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed); return .allow
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        received.append(data); client?.urlProtocol(self, didLoad: data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let folder = Self.folder {
            let name = String(format: "%.0f-%.0fs", began.timeIntervalSince1970 * 1000, -began.timeIntervalSinceNow)
            try? sent.write(to: folder.appending(path: name + "-request.json")); try? received.write(to: folder.appending(path: name + "-reply.txt"))
        }
        if let error { client?.urlProtocol(self, didFailWithError: error) } else { client?.urlProtocolDidFinishLoading(self) }
    }
}

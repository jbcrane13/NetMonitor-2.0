import Foundation

/// Ends a request at a redirect, so it reaches no host but the one it was meant for. The redirect
/// itself is then the response.
public final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    public func urlSession(
        _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

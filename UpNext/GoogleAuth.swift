////
///  GoogleAuth.swift
//
//  OAuth 2.0 for Google using ASWebAuthenticationSession + PKCE (no SDK).
//  Uses an "iOS" OAuth client from Google Cloud Console; iOS clients have no
//  client secret, and redirect to the reversed client ID URL scheme.
//
//  The refresh token is stored in the Keychain; access tokens live in memory.
//

import Foundation
import AuthenticationServices
import CryptoKit
import UIKit

enum GoogleAuthError: LocalizedError {
    case notConfigured
    case notSignedIn
    case cancelled
    case invalidCallback
    case server(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Google sign-in isn't configured (missing GoogleClientID in Info.plist)."
        case .notSignedIn: return "Signed out of Google. Sign in again to see Google events."
        case .cancelled: return "Sign-in was cancelled."
        case .invalidCallback: return "Google returned an unexpected response."
        case let .server(message): return message
        }
    }
}

@MainActor
final class GoogleAuth: NSObject {
    static let scopes = ["https://www.googleapis.com/auth/calendar.readonly"]

    private static let authorizeURL = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    private static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    private static let revokeURL = URL(string: "https://oauth2.googleapis.com/revoke")!
    private static let keychainAccount = "google.refreshToken"

    /// e.g. "1234-abcd.apps.googleusercontent.com"
    let clientID: String?

    private var accessToken: String?
    private var accessTokenExpiry: Date?
    private var refreshTask: Task<String, Error>?
    private var authSession: ASWebAuthenticationSession?

    private(set) var refreshToken: String? {
        didSet {
            if let refreshToken {
                Keychain.set(refreshToken, for: Self.keychainAccount)
            } else {
                Keychain.delete(Self.keychainAccount)
            }
        }
    }

    var isConfigured: Bool { clientID != nil }
    var isSignedIn: Bool { refreshToken != nil }

    init(clientID: String? = GoogleAuth.clientIDFromInfoPlist()) {
        self.clientID = clientID
        self.refreshToken = Keychain.get(Self.keychainAccount)
    }

    nonisolated static func clientIDFromInfoPlist() -> String? {
        guard
            let value = Bundle.main.object(forInfoDictionaryKey: "GoogleClientID") as? String,
            value.hasSuffix(".apps.googleusercontent.com")
        else { return nil }
        return value
    }

    /// "com.googleusercontent.apps.1234-abcd"
    private var redirectScheme: String? {
        guard let clientID else { return nil }
        return clientID.split(separator: ".").reversed().joined(separator: ".")
    }

    private var redirectURI: String? {
        redirectScheme.map { "\($0):/oauthredirect" }
    }

    // MARK: Sign in / out

    func signIn() async throws {
        guard let clientID, let redirectScheme, let redirectURI else {
            throw GoogleAuthError.notConfigured
        }

        let verifier = Self.randomURLSafeString(byteCount: 32)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = Self.randomURLSafeString(byteCount: 16)

        var components = URLComponents(url: Self.authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Self.scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            // Always return a refresh token, even if previously granted.
            URLQueryItem(name: "prompt", value: "consent"),
        ]

        let callbackURL = try await presentAuthSession(url: components.url!, callbackScheme: redirectScheme)

        let callbackItems = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func item(_ name: String) -> String? { callbackItems.first(where: { $0.name == name })?.value }

        if let error = item("error") {
            throw error == "access_denied" ? GoogleAuthError.cancelled : GoogleAuthError.server(error)
        }
        guard item("state") == state, let code = item("code") else {
            throw GoogleAuthError.invalidCallback
        }

        let response = try await tokenRequest([
            "grant_type": "authorization_code",
            "code": code,
            "client_id": clientID,
            "redirect_uri": redirectURI,
            "code_verifier": verifier,
        ])
        guard let refreshToken = response.refresh_token else {
            throw GoogleAuthError.server("Google didn't return a refresh token.")
        }
        self.refreshToken = refreshToken
        store(response)
    }

    func signOut() {
        if let token = refreshToken ?? accessToken {
            var request = URLRequest(url: Self.revokeURL)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Self.formEncode(["token": token])
            URLSession.shared.dataTask(with: request).resume()
        }
        clearTokens()
    }

    private func clearTokens() {
        refreshTask?.cancel()
        refreshTask = nil
        refreshToken = nil
        accessToken = nil
        accessTokenExpiry = nil
    }

    // MARK: Access tokens

    /// Returns a non-expired access token, refreshing if needed.
    func validAccessToken(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh,
           let accessToken,
           let accessTokenExpiry,
           accessTokenExpiry.timeIntervalSinceNow > 60
        {
            return accessToken
        }
        if let refreshTask {
            return try await refreshTask.value
        }

        guard let clientID else { throw GoogleAuthError.notConfigured }
        guard let refreshToken else { throw GoogleAuthError.notSignedIn }

        let task = Task<String, Error> {
            defer { self.refreshTask = nil }
            do {
                let response = try await tokenRequest([
                    "grant_type": "refresh_token",
                    "refresh_token": refreshToken,
                    "client_id": clientID,
                ])
                store(response)
                return response.access_token
            } catch let GoogleAuthError.server(code) where code == "invalid_grant" {
                // Revoked or expired; the user has to sign in again.
                clearTokens()
                throw GoogleAuthError.notSignedIn
            }
        }
        refreshTask = task
        return try await task.value
    }

    private func store(_ response: TokenResponse) {
        accessToken = response.access_token
        accessTokenExpiry = Date(timeIntervalSinceNow: TimeInterval(response.expires_in ?? 3600))
    }

    // MARK: Networking

    private struct TokenResponse: Decodable {
        let access_token: String
        let expires_in: Int?
        let refresh_token: String?
    }

    private struct ErrorResponse: Decodable {
        let error: String
        let error_description: String?
    }

    private func tokenRequest(_ params: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: Self.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formEncode(params)

        let (data, response) = try await URLSession.shared.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(statusCode) else {
            if let error = try? JSONDecoder().decode(ErrorResponse.self, from: data) {
                throw GoogleAuthError.server(error.error)
            }
            throw GoogleAuthError.server("Token request failed (HTTP \(statusCode)).")
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    private func presentAuthSession(url: URL, callbackScheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            // When start() fails the completion handler may *also* be called;
            // make sure we only resume once.
            let resumeOnce = ResumeOnce(continuation)
            let finish: @MainActor (Result<URL, Error>) -> Void = { [weak self] result in
                self?.authSession = nil
                resumeOnce.resume(with: result)
            }

            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { callbackURL, error in
                let result: Result<URL, Error>
                if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    result = .failure(GoogleAuthError.cancelled)
                } else if let error {
                    result = .failure(error)
                } else if let callbackURL {
                    result = .success(callbackURL)
                } else {
                    result = .failure(GoogleAuthError.invalidCallback)
                }
                Task { @MainActor in finish(result) }
            }
            session.presentationContextProvider = self
            // Share cookies with Safari so an existing Google login is reused.
            session.prefersEphemeralWebBrowserSession = false
            authSession = session
            if !session.start() {
                finish(.failure(GoogleAuthError.server("Couldn't start Google sign-in.")))
            }
        }
    }

    // MARK: Helpers

    private static func formEncode(_ params: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return params
            .map { key, value in
                "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
            }
            .joined(separator: "&")
            .data(using: .utf8)!
    }

    private static func randomURLSafeString(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

extension GoogleAuth: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let windowScene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
                ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            return windowScene?.keyWindow ?? windowScene?.windows.first ?? ASPresentationAnchor()
        }
    }
}

/// Resumes a continuation at most once.
@MainActor
private final class ResumeOnce {
    private var continuation: CheckedContinuation<URL, Error>?

    init(_ continuation: CheckedContinuation<URL, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<URL, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}

// MARK: - Keychain

enum Keychain {
    private static let service = Bundle.main.bundleIdentifier ?? "UpNext"

    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func get(_ account: String) -> String? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard
            SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
            let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, for account: String) {
        let data = Data(value.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(account)
            item.merge(attributes) { $1 }
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    static func delete(_ account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }
}

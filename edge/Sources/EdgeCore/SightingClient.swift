import Foundation

/// Who the backend says a face belongs to.
public struct Identity: Codable, Equatable, Sendable {
    public var status: String  // known | uncertain | new
    public var personID: String
    public var code: String
    public var name: String?
    public var distance: Double?

    enum CodingKeys: String, CodingKey {
        case status, code, distance
        case personID = "person_id"
        case name = "display_name"
    }
}

/// Sends face sightings to the backend (`POST /sightings`).
public final class SightingClient: @unchecked Sendable {
    public let baseURL: URL
    private let session: URLSession

    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    struct Body: Encodable {
        let kind = "face"
        let model_version: String
        let vector: [Float]
        let face_jpeg_base64: String
    }

    public func send(_ fingerprint: FaceFingerprinter.Fingerprint, completion: @escaping @Sendable (Result<Identity, Error>) -> Void) {
        var request = URLRequest(url: baseURL.appendingPathComponent("sightings"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 5
        do {
            request.httpBody = try JSONEncoder().encode(Body(
                model_version: FaceFingerprinter.modelVersion, vector: fingerprint.vector,
                face_jpeg_base64: fingerprint.jpeg.base64EncodedString()))
        } catch {
            completion(.failure(error))
            return
        }
        session.dataTask(with: request) { data, response, error in
            if let error { return completion(.failure(error)) }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), let data else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                return completion(.failure(URLError(.badServerResponse, userInfo: ["status": code])))
            }
            completion(Result { try JSONDecoder().decode(Identity.self, from: data) })
        }.resume()
    }
}

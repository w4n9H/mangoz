import Foundation

/// 确定性 multipart/form-data（照搬 MangoX `MiniMaxClient.multipartBody`）：
/// 字段序固定、CRLF（RFC 7578），便于逐字节断言。
public enum MultipartForm {
    public static func body(
        boundary: String,
        fields: [(name: String, value: String)],
        fileField: String,
        fileName: String,
        mimeType: String,
        fileData: Data
    ) -> Data {
        var body = Data()
        func line(_ s: String) { body.append(Data(s.utf8)) }
        for field in fields {
            line("--\(boundary)\r\n")
            line("Content-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n")
            line("\(field.value)\r\n")
        }
        line("--\(boundary)\r\n")
        line("Content-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(fileName)\"\r\n")
        line("Content-Type: \(mimeType)\r\n\r\n")
        body.append(fileData)
        line("\r\n--\(boundary)--\r\n")
        return body
    }

    public static func audioUploadBody(
        boundary: String,
        model: String,
        audio: Data,
        fileName: String = "speech.m4a",
        mimeType: String = "audio/m4a"
    ) -> Data {
        body(
            boundary: boundary,
            fields: [("model", model)],
            fileField: "file",
            fileName: fileName,
            mimeType: mimeType,
            fileData: audio
        )
    }
}

//  GRPCWebReportEvents.swift — how a gRPC-web answer ended, as the native SDK reads it.
//
//  Ported from the native SDK (`GRPCWebReportEvents.outcome`, the response half). `ReportWire` keeps the
//  `ReportEvents` request and its own outcome rules (the report path is unchanged); the sealed-message
//  fetcher (`GRPCWebSealedMessageFetcher`, H15) classifies its answer with this one.

import Foundation

enum GRPCWebReportEvents {
  static let contentType = "application/grpc-web+proto"

  /// How a call ended.
  enum Outcome: Equatable {
    case success
    /// The HTTP status was not 2xx.
    case httpFailure(status: Int)
    /// The server answered with a non-zero `grpc-status`.
    case grpcFailure(status: Int, message: String?)
    /// A frame was cut short, or the answer carries no `grpc-status` at all.
    case malformed
  }

  /// Reads the outcome of the call. The status is in the `0x80` trailer frame, or in the `grpc-status` header.
  /// A 2xx answer that carries neither is `malformed`, not a success: an intermediary that answers 200 on its own
  /// (a captive portal, a proxy error page) must not be taken for an answer.
  static func outcome(httpStatus: Int, headerGrpcStatus: String?, body: Data) -> Outcome {
    guard (200..<300).contains(httpStatus) else { return .httpFailure(status: httpStatus) }
    var trailer: [String: String] = [:]
    let bytes = [UInt8](body)
    var offset = 0
    while offset < bytes.count {
      guard bytes.count - offset >= 5 else { return .malformed }
      let flag = bytes[offset]
      let length = bytes[(offset + 1)...(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
      offset += 5
      guard length >= 0, offset + length <= bytes.count else { return .malformed }
      if flag & 0x80 != 0 {
        let text = String(decoding: bytes[offset..<(offset + length)], as: UTF8.self)
        for (key, value) in parseTrailer(text) { trailer[key] = value }
      }
      offset += length
    }
    let rawStatus = trailer["grpc-status"] ?? headerGrpcStatus
    guard let rawStatus else { return .malformed }
    guard let status = Int(rawStatus.trimmingCharacters(in: .whitespaces)) else { return .malformed }
    guard status != 0 else { return .success }
    return .grpcFailure(status: status, message: trailer["grpc-message"])
  }

  static func parseTrailer(_ text: String) -> [String: String] {
    var result: [String: String] = [:]
    for line in text.split(whereSeparator: \.isNewline) {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      result[key] = value
    }
    return result
  }
}

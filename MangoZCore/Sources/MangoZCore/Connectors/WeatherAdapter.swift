import Foundation

/// 天气接口抓取器（测试可注入假实现；默认 URLSession）。
public protocol WeatherFetching: Sendable {
    func fetch(_ url: URL) async throws -> (data: Data, statusCode: Int)
}

public struct URLSessionWeatherFetcher: WeatherFetching {
    public init() {}

    public func fetch(_ url: URL) async throws -> (data: Data, statusCode: Int) {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }
}

/// 天气连接器适配器（公开天气接口，只读、无需系统权限 / 凭证）：
/// `weather.current` / `weather.forecast` 按城市名查 Open-Meteo（先 geocoding 取经纬度，再查实况 / 预报）；
/// 不读系统定位、不读你的位置，数据只含天气。
public final class WeatherAdapter: ConnectorAdapter, @unchecked Sendable {
    public let connectorID = "weather"
    private let fetcher: any WeatherFetching

    static let geocodingBase = "https://geocoding-api.open-meteo.com/v1/search"
    static let forecastBase = "https://api.open-meteo.com/v1/forecast"

    public init(fetcher: any WeatherFetching = URLSessionWeatherFetcher()) {
        self.fetcher = fetcher
    }

    public func connectProbe() async throws {
        _ = try await geocode(city: "北京")
    }

    public func perform(
        tool: String, args: JSONValue, idempotencyKey: String?
    ) async throws -> ConnectorAdapterOutput {
        switch tool {
        case "weather.current":
            return try await current(args)
        case "weather.forecast":
            return try await forecast(args)
        default:
            throw ConnectorAdapterError.unsupported("天气没有这个动作：\(tool)")
        }
    }

    // MARK: - 动作

    private func current(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let city = try cityArg(args)
        let place = try await geocode(city: city)
        let queryItems = [
            URLQueryItem(name: "latitude", value: Self.coordinate(place.latitude)),
            URLQueryItem(name: "longitude", value: Self.coordinate(place.longitude)),
            URLQueryItem(
                name: "current",
                value: "temperature_2m,relative_humidity_2m,apparent_temperature,weather_code,wind_speed_10m"
            ),
            URLQueryItem(name: "timezone", value: "auto"),
        ]
        let root = try await get(base: Self.forecastBase, queryItems: queryItems)
        guard let now = root["current"]?.objectValue,
              let temperature = Self.number(now["temperature_2m"]),
              let code = Self.number(now["weather_code"]) else {
            throw ConnectorAdapterError.failed("天气服务返回格式不对")
        }
        let weather = Self.weatherLabel(Int(code))
        let roundedTemp = Int(temperature.rounded())
        let feels = Self.number(now["apparent_temperature"]).map { Int($0.rounded()) }
        let humidity = Self.number(now["relative_humidity_2m"]).map { Int($0.rounded()) }
        let wind = Self.number(now["wind_speed_10m"]).map { Int($0.rounded()) }
        var object: [String: JSONValue] = [
            "city": .string(place.name),
            "weather": .string(weather),
            "weather_code": .int(Int64(Int(code))),
            "temperature": .int(Int64(roundedTemp)),
            "observed_at": .string(now["time"]?.stringValue ?? ""),
        ]
        if let feels { object["feels_like"] = .int(Int64(feels)) }
        if let humidity { object["humidity"] = .int(Int64(humidity)) }
        if let wind { object["wind"] = .int(Int64(wind)) }
        var summary = "\(place.name)现在\(weather) \(roundedTemp)°C"
        var extras: [String] = []
        if let feels { extras.append("体感 \(feels)°C") }
        if let humidity { extras.append("湿度 \(humidity)%") }
        if !extras.isEmpty { summary += "（\(extras.joined(separator: "，"))）" }
        return ConnectorAdapterOutput(
            content: ConnectorJSON.text(.object(object)),
            summary: summary
        )
    }

    private func forecast(_ args: JSONValue) async throws -> ConnectorAdapterOutput {
        let city = try cityArg(args)
        let days = min(max(args.optionalInt("days") ?? 3, 1), 7)
        let place = try await geocode(city: city)
        let queryItems = [
            URLQueryItem(name: "latitude", value: Self.coordinate(place.latitude)),
            URLQueryItem(name: "longitude", value: Self.coordinate(place.longitude)),
            URLQueryItem(
                name: "daily",
                value: "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"
            ),
            URLQueryItem(name: "forecast_days", value: "\(days)"),
            URLQueryItem(name: "timezone", value: "auto"),
        ]
        let root = try await get(base: Self.forecastBase, queryItems: queryItems)
        guard let daily = root["daily"]?.objectValue,
              let dates = daily["time"]?.arrayValue,
              let codes = daily["weather_code"]?.arrayValue,
              let highs = daily["temperature_2m_max"]?.arrayValue,
              let lows = daily["temperature_2m_min"]?.arrayValue else {
            throw ConnectorAdapterError.failed("天气服务返回格式不对")
        }
        let rains = daily["precipitation_probability_max"]?.arrayValue ?? []
        let count = min(dates.count, codes.count, highs.count, lows.count, days)
        var rows: [JSONValue] = []
        for index in 0..<count {
            guard let date = dates[index].stringValue,
                  let code = Self.number(codes[index]),
                  let high = Self.number(highs[index]),
                  let low = Self.number(lows[index]) else { continue }
            var row: [String: JSONValue] = [
                "date": .string(date),
                "weather": .string(Self.weatherLabel(Int(code))),
                "weather_code": .int(Int64(Int(code))),
                "high": .int(Int64(high.rounded())),
                "low": .int(Int64(low.rounded())),
            ]
            if index < rains.count, let rain = Self.number(rains[index]) {
                row["rain_probability"] = .int(Int64(rain.rounded()))
            }
            rows.append(.object(row))
        }
        return ConnectorAdapterOutput(
            content: ConnectorJSON.array(rows),
            summary: "查了\(place.name)未来 \(days) 天天气"
        )
    }

    // MARK: - 接口

    private struct Place {
        let name: String
        let latitude: Double
        let longitude: Double
    }

    private func cityArg(_ args: JSONValue) throws -> String {
        guard let raw = args.optionalString("city") else {
            throw ConnectorAdapterError.argsInvalid("查天气需要 city（城市名）")
        }
        let city = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !city.isEmpty, city.count <= 80 else {
            throw ConnectorAdapterError.argsInvalid("查天气需要 city（城市名）")
        }
        return city
    }

    private func geocode(city: String) async throws -> Place {
        let queryItems = [
            URLQueryItem(name: "name", value: city),
            URLQueryItem(name: "count", value: "1"),
            URLQueryItem(name: "language", value: "zh"),
            URLQueryItem(name: "format", value: "json"),
        ]
        let root = try await get(base: Self.geocodingBase, queryItems: queryItems)
        guard let first = root["results"]?.arrayValue?.first?.objectValue,
              let latitude = Self.number(first["latitude"]),
              let longitude = Self.number(first["longitude"]) else {
            throw ConnectorAdapterError.argsInvalid("找不到这个城市：\(city)")
        }
        return Place(
            name: first["name"]?.stringValue ?? city,
            latitude: latitude,
            longitude: longitude
        )
    }

    private func get(base: String, queryItems: [URLQueryItem]) async throws -> JSONValue {
        guard var components = URLComponents(string: base) else {
            throw ConnectorAdapterError.failed("天气服务地址不对")
        }
        components.queryItems = queryItems
        guard let url = components.url else {
            throw ConnectorAdapterError.failed("天气服务地址不对")
        }
        let data: Data
        let status: Int
        do {
            (data, status) = try await fetcher.fetch(url)
        } catch let error as URLError where error.code == .timedOut {
            throw ConnectorAdapterError.timeout
        } catch {
            throw ConnectorAdapterError.failed("天气服务连不上：\(error.localizedDescription)")
        }
        guard status == 200 else {
            throw ConnectorAdapterError.failed("天气服务返回 \(status)")
        }
        guard let parsed = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw ConnectorAdapterError.failed("天气服务返回格式不对")
        }
        return parsed
    }

    // MARK: - 数值 / 文案

    private static func number(_ value: JSONValue?) -> Double? {
        guard let value else { return nil }
        switch value {
        case .int(let int): return Double(int)
        case .double(let double): return double
        default: return nil
        }
    }

    private static func coordinate(_ value: Double) -> String {
        String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    /// WMO weather code → 中文天气（Open-Meteo 口径）。
    static func weatherLabel(_ code: Int) -> String {
        switch code {
        case 0: return "晴"
        case 1: return "晴间多云"
        case 2: return "多云"
        case 3: return "阴"
        case 45, 48: return "雾"
        case 51, 53, 55: return "毛毛雨"
        case 56, 57: return "冻毛毛雨"
        case 61: return "小雨"
        case 63: return "中雨"
        case 65: return "大雨"
        case 66, 67: return "冻雨"
        case 71: return "小雪"
        case 73: return "中雪"
        case 75: return "大雪"
        case 77: return "米雪"
        case 80: return "阵雨"
        case 81: return "强阵雨"
        case 82: return "暴雨"
        case 85: return "阵雪"
        case 86: return "强阵雪"
        case 95: return "雷阵雨"
        case 96: return "雷阵雨伴冰雹"
        case 99: return "强雷阵雨伴冰雹"
        default: return "天气代码\(code)"
        }
    }
}

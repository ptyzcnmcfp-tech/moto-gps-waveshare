import Foundation
import MotoNavigationCore

struct WeatherHourForecast: Identifiable, Equatable, Sendable {
    let id: Int
    let timeString: String
    let hourLabel: String
    let temperature: Double
    let precipitationProbability: Int
    let weatherCode: Int
}

struct WeatherDayForecast: Identifiable, Equatable, Sendable {
    let id: String
    let dateString: String
    let dayLabel: String
    let highTemperature: Double
    let lowTemperature: Double
    let precipitationProbability: Int
    let weatherCode: Int
}

struct WeatherForecast: Equatable, Sendable {
    let currentTemperature: Double
    let currentPrecipitationProbability: Int
    let currentWeatherCode: Int
    let next24Hours: [WeatherHourForecast]
    let next7Days: [WeatherDayForecast]
}

enum WeatherServiceError: Error, Equatable {
    case missingLocation
    case invalidResponse
    case networkFailure(String)
}

private struct OpenMeteoEnvelope: Decodable {
    let current: Current?
    let hourly: Hourly?
    let daily: Daily?

    struct Current: Decodable {
        let temperature_2m: Double?
        let precipitation_probability: Int?
        let weather_code: Int?
    }

    struct Hourly: Decodable {
        let time: [String]?
        let precipitation_probability: [Int?]?
        let temperature_2m: [Double?]?
        let weather_code: [Int?]?
    }

    struct Daily: Decodable {
        let time: [String]?
        let temperature_2m_max: [Double?]?
        let temperature_2m_min: [Double?]?
        let precipitation_probability_max: [Int?]?
        let weather_code: [Int?]?
    }
}

/// Open-Meteo client tuned for the round display.
///
/// The display has one icon per hour and one icon per forecast day, so the
/// numbers it shows must be the ones a person would use when looking out of
/// the window:
/// * the current icon and the first hour icon come from the same hourly
///   bucket, so they can never disagree;
/// * the daily icon is the dominant daytime (09:00-18:00) condition instead of
///   Open-Meteo's "most severe code of the whole day", which otherwise paints
///   a sunny afternoon as fog or rain because of a single dawn/night hour.
final class OpenMeteoWeatherService: @unchecked Sendable {
    /// Weather requests go through the MOTO GPS gateway so they do not depend
    /// on api.open-meteo.com being reachable from the rider's network.
    private static var gatewayForecastURL: URL? {
        let base = AppConfiguration.gatewayBaseURL
        guard base.host?.isEmpty == false,
              base.host != "example.invalid",
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        else { return nil }
        var path = components.path
        if !path.hasSuffix("/") { path += "/" }
        path += "v1/weather"
        components.path = path
        components.query = nil
        return components.url
    }

    private static let timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    private let session: URLSession
    private let decoder = JSONDecoder()

    init(session: URLSession = .shared) {
        self.session = session
    }

    func fetchForecast(for point: WGS84Point?) async throws -> WeatherForecast {
        guard let point, point.isValid else { throw WeatherServiceError.missingLocation }

        // api.open-meteo.com is frequently unreachable from mainland China
        // networks (both cellular and home Wi-Fi), which left the round display
        // frozen on the previous snapshot while only the clock kept ticking.
        // The gateway proxies the same endpoint through our own domain, which
        // is reachable there; keep the direct host only as a last resort.
        var components = URLComponents()
        if let base = Self.gatewayForecastURL {
            components.scheme = base.scheme
            components.host = base.host
            components.port = base.port
            components.path = base.path
        } else {
            components.scheme = "https"
            components.host = "api.open-meteo.com"
            components.path = "/v1/forecast"
        }
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.7f", point.latitudeDeg)),
            URLQueryItem(name: "longitude", value: String(format: "%.7f", point.longitudeDeg)),
            URLQueryItem(name: "current",
                         value: "temperature_2m,precipitation_probability,weather_code"),
            URLQueryItem(name: "hourly",
                         value: "precipitation_probability,temperature_2m,weather_code"),
            URLQueryItem(name: "daily",
                         value: "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"),
            URLQueryItem(name: "timezone", value: "Asia/Shanghai"),
            URLQueryItem(name: "forecast_days", value: "7")
        ]
        guard let url = components.url else { throw WeatherServiceError.invalidResponse }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200 ..< 300).contains(http.statusCode) else {
                throw WeatherServiceError.invalidResponse
            }
            let envelope = try decoder.decode(OpenMeteoEnvelope.self, from: data)
            return try Self.mapEnvelope(envelope)
        } catch let error as WeatherServiceError {
            throw error
        } catch {
            throw WeatherServiceError.networkFailure(error.localizedDescription)
        }
    }

    private static func mapEnvelope(_ envelope: OpenMeteoEnvelope) throws -> WeatherForecast {
        guard let current = envelope.current,
              let temperature = current.temperature_2m else {
            throw WeatherServiceError.invalidResponse
        }

        let hours = mapHours(envelope.hourly)
        let days = mapDays(envelope.daily, hourly: envelope.hourly)
        guard !hours.isEmpty || !days.isEmpty else { throw WeatherServiceError.invalidResponse }

        // Anchor the big icon to the bucket shown in the first hour column.
        let currentCode = currentHourCode(envelope.hourly) ?? current.weather_code ?? 0
        // The "降雨 x%" line is a probability, not an observation; prefer the
        // hourly probability at the current bucket for the same reason.
        let currentProbability = currentHourProbability(envelope.hourly)
            ?? current.precipitation_probability ?? 0

        return WeatherForecast(
            currentTemperature: temperature,
            currentPrecipitationProbability: currentProbability,
            currentWeatherCode: currentCode,
            next24Hours: Array(hours.prefix(24)),
            next7Days: days)
    }

    private static func mapHours(_ hourly: OpenMeteoEnvelope.Hourly?) -> [WeatherHourForecast] {
        guard let hourly, let times = hourly.time else { return [] }
        let probabilities = hourly.precipitation_probability ?? []
        let temperatures = hourly.temperature_2m ?? []
        let codes = hourly.weather_code ?? []

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let now = Date()
        let currentHour = calendar.date(
            bySettingHour: calendar.component(.hour, from: now),
            minute: 0,
            second: 0,
            of: now) ?? now
        let parser = makeParser()

        return times.enumerated().compactMap { index, time in
            guard index < temperatures.count,
                  let temperature = temperatures[index],
                  let hourDate = parser.date(from: time),
                  hourDate >= currentHour
            else { return nil }
            let probability = index < probabilities.count ? (probabilities[index] ?? 0) : 0
            let code = index < codes.count ? (codes[index] ?? 0) : 0
            return WeatherHourForecast(
                id: index,
                timeString: time,
                hourLabel: hourLabel(from: time),
                temperature: temperature,
                precipitationProbability: probability,
                weatherCode: code)
        }
    }

    private static func mapDays(
        _ daily: OpenMeteoEnvelope.Daily?,
        hourly: OpenMeteoEnvelope.Hourly?
    ) -> [WeatherDayForecast] {
        guard let daily, let times = daily.time else { return [] }
        let highs = daily.temperature_2m_max ?? []
        let lows = daily.temperature_2m_min ?? []
        let probabilities = daily.precipitation_probability_max ?? []
        let codes = daily.weather_code ?? []
        return times.enumerated().compactMap { index, date in
            guard index < highs.count, let high = highs[index],
                  index < lows.count, let low = lows[index] else { return nil }
            let daytime = daytimeProfile(for: date, hourly: hourly)
            let probability = daytime?.probability
                ?? (index < probabilities.count ? probabilities[index] : nil) ?? 0
            let code = daytime?.code
                ?? (index < codes.count ? codes[index] : nil) ?? 0
            return WeatherDayForecast(
                id: date,
                dateString: date,
                dayLabel: dayLabel(from: date, index: index),
                highTemperature: high,
                lowTemperature: low,
                precipitationProbability: probability,
                weatherCode: code)
        }
    }

    /// Dominant condition and peak rain probability between 09:00 and 18:00 on
    /// the given yyyy-MM-dd date. Returns nil when the hourly block does not
    /// cover that date.
    private static func daytimeProfile(
        for date: String,
        hourly: OpenMeteoEnvelope.Hourly?
    ) -> (code: Int, probability: Int)? {
        guard let hourly, let times = hourly.time else { return nil }
        let codes = hourly.weather_code ?? []
        let probabilities = hourly.precipitation_probability ?? []
        var counts: [Int: Int] = [:]
        var peakProbability = 0
        var sawHour = false

        for (index, time) in times.enumerated() where time.hasPrefix(date) {
            guard let hour = hourOfDay(from: time), hour >= 9, hour <= 18 else { continue }
            sawHour = true
            if index < codes.count, let code = codes[index] {
                counts[code, default: 0] += 1
            }
            if index < probabilities.count, let probability = probabilities[index] {
                peakProbability = max(peakProbability, probability)
            }
        }
        guard sawHour else { return nil }
        guard let dominant = counts.max(by: { lhs, rhs in
            lhs.value == rhs.value
                ? conditionRank(lhs.key) < conditionRank(rhs.key)
                : lhs.value < rhs.value
        })?.key else { return nil }
        return (dominant, peakProbability)
    }

    private static func currentHourCode(_ hourly: OpenMeteoEnvelope.Hourly?) -> Int? {
        currentHourValue(hourly?.time, hourly?.weather_code)
    }

    private static func currentHourProbability(_ hourly: OpenMeteoEnvelope.Hourly?) -> Int? {
        currentHourValue(hourly?.time, hourly?.precipitation_probability)
    }

    private static func currentHourValue<T>(
        _ times: [String]?,
        _ values: [T?]?
    ) -> T? {
        guard let times, let values else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let now = Date()
        let todayKey = dayKey(from: now)
        let hour = calendar.component(.hour, from: now)
        if let index = times.firstIndex(where: {
            $0.hasPrefix(todayKey) && hourOfDay(from: $0) == hour
        }), index < values.count {
            return values[index]
        }
        return nil
    }

    /// WMO codes sorted by how "notable" they are, so a tie between a clear
    /// hour and a showery hour resolves to the showery one instead of hiding
    /// it. Clear sky remains the winner whenever it genuinely dominates.
    private static func conditionRank(_ code: Int) -> Int {
        switch code {
        case 0: return 0
        case 1: return 1
        case 2: return 2
        case 45, 48: return 3
        case 3: return 4
        case 51, 53, 55, 56, 57: return 5
        case 61, 63, 65, 66, 67: return 6
        case 71, 73, 75, 77: return 7
        case 80, 81, 82: return 8
        case 85, 86: return 9
        case 95, 96, 99: return 10
        default: return 3
        }
    }

    private static func hourOfDay(from timeString: String) -> Int? {
        let parts = timeString.split(separator: "T")
        guard parts.count == 2 else { return nil }
        return Int(parts[1].prefix(2))
    }

    private static func dayKey(from date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }

    private static func makeParser() -> DateFormatter {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd'T'HH:mm"
        parser.timeZone = timeZone
        return parser
    }

    private static func hourLabel(from timeString: String) -> String {
        let parts = timeString.split(separator: "T")
        guard parts.count == 2 else { return timeString }
        return String(parts[1].prefix(2)) + ":00"
    }

    private static func dayLabel(from dateString: String, index: Int) -> String {
        if index == 0 { return "今天" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = timeZone
        guard let date = formatter.date(from: dateString) else { return dateString }
        // The round display's two forecast rows show bare day numbers
        // ("28日", "29日") rather than month + day.
        formatter.dateFormat = "d日"
        return formatter.string(from: date)
    }
}

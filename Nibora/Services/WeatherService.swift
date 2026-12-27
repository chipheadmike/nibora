//
//  WeatherService.swift
//  Nibora
//

import Foundation
import CoreLocation
import MapKit

/// Keeps a cached current temperature fresh in the background so the
/// timestamp hotkey (which must feel instant) never has to wait on a
/// network call — it just reads whatever's already cached. No API key
/// needed: MKGeocodingRequest (a system service, not device-location
/// tracking, so no location permission prompt) turns the zip code into
/// coordinates, and Open-Meteo's free public API turns those into a
/// temperature, the same plain-URLSession-REST pattern already used for the
/// Claude/ChatGPT providers elsewhere in this app.
@Observable
final class WeatherService {
    private(set) var currentTemperatureText: String?
    private(set) var currentConditionEmoji: String?

    /// What the timestamp hotkey and Settings' "Current" display actually
    /// show — the condition emoji and temperature together, or just the
    /// temperature if the condition code wasn't decodable for some reason
    /// (the two are always fetched together, so this is mostly a defensive
    /// fallback rather than something expected to occur in practice).
    var currentWeatherText: String? {
        guard let currentTemperatureText else { return nil }
        guard let currentConditionEmoji else { return currentTemperatureText }
        return "\(currentConditionEmoji) \(currentTemperatureText)"
    }

    private var lastFetchedZipCode: String?
    private var lastFetchedAt: Date?
    private let freshnessWindow: TimeInterval = 20 * 60

    /// Safe to call often — only actually fetches when the zip code changed
    /// or the cache has aged past freshnessWindow.
    func refreshIfNeeded(zipCode: String) {
        let trimmed = zipCode.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            currentTemperatureText = nil
            currentConditionEmoji = nil
            lastFetchedZipCode = nil
            lastFetchedAt = nil
            return
        }

        if trimmed != lastFetchedZipCode {
            currentTemperatureText = nil
            currentConditionEmoji = nil
        } else if let lastFetchedAt, Date().timeIntervalSince(lastFetchedAt) < freshnessWindow {
            return
        }

        Task { [weak self] in
            await self?.fetch(zipCode: trimmed)
        }
    }

    private func fetch(zipCode: String) async {
        do {
            let coordinate = try await Self.geocode(zipCode: zipCode)
            let conditions = try await Self.fetchConditions(latitude: coordinate.latitude, longitude: coordinate.longitude)
            currentTemperatureText = "\(conditions.temperature)F"
            currentConditionEmoji = Self.conditionEmoji(forWMOCode: conditions.weatherCode)
            lastFetchedZipCode = zipCode
            lastFetchedAt = Date()
        } catch {
            // A background refresh failing (offline, bad zip, API hiccup)
            // just leaves whatever was cached before in place.
        }
    }

    /// Open-Meteo's `weather_code` is the WMO's standard numeric weather-
    /// interpretation code — the same small, stable set used across
    /// basically every weather API, not something specific to this one.
    /// Collapsed to one representative emoji per the handful of conditions
    /// that are actually visually distinct; unrecognized codes fall back
    /// to nil rather than guessing.
    private static func conditionEmoji(forWMOCode code: Int) -> String? {
        switch code {
        case 0: return "☀️"
        case 1: return "🌤️"
        case 2: return "⛅"
        case 3: return "☁️"
        case 45, 48: return "🌫️"
        case 51, 53, 55, 56, 57, 80, 81, 82: return "🌦️"
        case 61, 63, 65, 66, 67: return "🌧️"
        case 71, 73, 75, 77, 85, 86: return "❄️"
        case 95, 96, 99: return "⛈️"
        default: return nil
        }
    }

    /// CLGeocoder — used here until now — is deprecated as of macOS 26 in
    /// favor of MapKit, and on this machine's macOS it doesn't just emit a
    /// deprecation warning: it actually stopped completing at all (confirmed
    /// independent of this app's sandbox — a bare, unsandboxed command-line
    /// script calling CLGeocoder for the same zip code hung identically),
    /// which is why the timestamp hotkey silently stopped including
    /// weather. MKGeocodingRequest is Apple's documented replacement and
    /// resolves the same zip codes correctly on this OS.
    private static func geocode(zipCode: String) async throws -> CLLocationCoordinate2D {
        guard let request = MKGeocodingRequest(addressString: zipCode) else {
            throw WeatherServiceError.geocodingFailed
        }
        guard let coordinate = try await request.mapItems.first?.location.coordinate else {
            throw WeatherServiceError.geocodingFailed
        }
        return coordinate
    }

    private static func fetchConditions(latitude: Double, longitude: Double) async throws -> (temperature: Int, weatherCode: Int) {
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(latitude)),
            URLQueryItem(name: "longitude", value: String(longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code"),
            URLQueryItem(name: "temperature_unit", value: "fahrenheit")
        ]
        guard let url = components.url else { throw WeatherServiceError.badURL }

        let (data, _) = try await URLSession.shared.data(from: url)
        let response = try JSONDecoder().decode(OpenMeteoResponse.self, from: data)
        return (Int(response.current.temperature2m.rounded()), response.current.weatherCode)
    }

    private struct OpenMeteoResponse: Decodable {
        struct Current: Decodable {
            let temperature2m: Double
            let weatherCode: Int

            private enum CodingKeys: String, CodingKey {
                case temperature2m = "temperature_2m"
                case weatherCode = "weather_code"
            }
        }
        let current: Current
    }

    private enum WeatherServiceError: Error {
        case geocodingFailed
        case badURL
    }
}

import SwiftUI

struct VehiclePractice: Codable {
    var range = ""
    var specs = ""
    var assists = ""
    var acceleration = [Double]()
    var deceleration = [Double]()

    static func key(_ car: String, _ tune: String) -> String {
        let parts = [car, tune].map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return parts[0].isEmpty ? "" : "practice.\(parts[0].utf8.count).\(parts[0]).\(parts[1])"
    }

    static func load(_ key: String) -> Self? {
        guard !key.isEmpty, let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(_ key: String) {
        guard !key.isEmpty, let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    mutating func record(_ rate: Double) {
        guard abs(rate) >= 0.7, abs(rate) <= 14 else { return }
        if rate > 0 { acceleration = Array((acceleration + [rate]).suffix(160)) }
        else { deceleration = Array((deceleration + [-rate]).suffix(160)) }
    }

    func capacity(_ samples: [Double]) -> Double? {
        guard samples.count >= 12 else { return nil }
        return samples.sorted()[samples.count * 4 / 5]
    }
}

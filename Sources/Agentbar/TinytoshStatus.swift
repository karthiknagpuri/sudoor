// TinytoshStatus.swift — discovery + live status of Tinytosh smart displays
// (the tiny Macintosh-style ESP32 desk gadget) for the menu-bar dropdown.
// The device advertises `_http._tcp` via mDNS as "tinytosh-XXXX" and serves
// its full state as JSON at GET /update, so discovery is a short Bonjour
// browse and status is one small HTTP fetch — both off the main thread,
// both only on demand (menu open / rescan), keeping the app at zero extra
// wakeups while the menu is closed.

import AppKit
import Network

struct TinytoshDevice: Equatable {
    /// mDNS service instance name, e.g. "tinytosh-ab12".
    let name: String
    /// The firmware registers the same name as its mDNS hostname.
    var host: String { name + ".local" }
}

final class TinytoshModel {
    private(set) var devices: [TinytoshDevice] = []
    private(set) var hasScanned = false
    /// host → glanceable line ("14:05 · 23.4° · 61% rh"), from GET /update.
    private(set) var statusLines: [String: String] = [:]
    /// Fires on the main thread whenever discovery or a status fetch lands.
    var onChange: (() -> Void)?

    private var browser: NWBrowser?
    private var stopWork: DispatchWorkItem?

    /// Short browse window — mDNS answers arrive within a second or two, so
    /// the browser is torn down after 4s rather than kept alive forever.
    func scan() {
        browser?.cancel()
        let b = NWBrowser(for: .bonjour(type: "_http._tcp", domain: nil), using: NWParameters())
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { r -> TinytoshDevice? in
                guard case let .service(name, _, _, _) = r.endpoint,
                      name.lowercased().contains("tinytosh") else { return nil }
                return TinytoshDevice(name: name)
            }.sorted { $0.name < $1.name }
            DispatchQueue.main.async {
                guard let self else { return }
                if found != self.devices {
                    self.devices = found
                    self.onChange?()
                }
                for d in found { self.fetchStatus(d) }
            }
        }
        b.start(queue: .global(qos: .userInitiated))
        browser = b

        stopWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.browser?.cancel()
                self.browser = nil
                self.hasScanned = true
                self.onChange?()
            }
        }
        stopWork = w
        DispatchQueue.global().asyncAfter(deadline: .now() + 4, execute: w)
    }

    /// GET /update returns the device's whole state; only a few glanceable
    /// fields make the menu line — the rest belongs in the web panel.
    private func fetchStatus(_ device: TinytoshDevice) {
        guard let url = URL(string: "http://\(device.host)/update") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self, let data,
                  let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            var parts: [String] = []
            if let t = o["time"] as? String, !t.isEmpty { parts.append(t) }
            if let temp = o["temp"] as? String { parts.append(temp + "°") }
            if let hum = o["humidity"] as? String { parts.append(hum + "% rh") }
            let line = parts.isEmpty ? "online" : parts.joined(separator: " · ")
            DispatchQueue.main.async {
                self.statusLines[device.host] = line
                self.onChange?()
            }
        }.resume()
    }
}

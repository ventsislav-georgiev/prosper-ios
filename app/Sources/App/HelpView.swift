import SwiftUI

/// Lightweight "how it works" sheet — opened from the `?` toolbar item. Explains
/// the Prosper + dch + Tailscale connection model and how to get set up. Kept off
/// the daily path so it never gets in the way of users with machines already saved.
struct HelpView: View {
    @Environment(\.dismiss) private var dismiss

    private let prosperURL = URL(string: "https://github.com/ventsislav-georgiev/prosper")!
    private let tailscaleURL = URL(string: "https://tailscale.com/download")!

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Prosper Remote Terminal attaches to terminal sessions running on your Mac or Linux machine, so you can pick up the exact same session from your phone — output and all.")
                } header: { Text("What it is") }

                Section {
                    label("desktopcomputer", "A host serves your sessions",
                          "Prosper (Mac) or dch serve (Mac or Linux) hosts your terminal sessions (dch) and listens only on its Tailscale address.")
                    label("network", "Connected over Tailscale",
                          "Your phone and the host join the same private network. Nothing is exposed to the public internet.")
                    label("lock.open", "No passwords",
                          "Tailscale is the security boundary — the host only accepts peers already on your tailnet.")
                    label("arrow.triangle.2.circlepath", "Survives drops",
                          "Sessions keep running on the host. Lose signal and it silently reconnects right where you left off.")
                } header: { Text("How it works") }

                Section {   // #2945
                    label("key", "A Mac proves who it is",
                          "Prosper on a Mac has a key of its own. This device learns it on the first connection, and from then on talks to that Mac only when it proves the same key, encrypted on top of Tailscale. dch serve has no key.")
                    label("qrcode", "Confirm the key with the Mac's code",   // #3598
                          "\(PairText.place) It shows a code. Here: Machines, Edit, then \(PairText.scans ? "Scan Code or Type Code" : "Type Code"). Scan or type only what your Mac's own screen shows.")
                    label("wifi.exclamationmark", "Can't reach a Mac that is on",
                          "A Mac with a key is reached on port 8772 alone. If your Tailscale rules let only port 8771 through, this device says it can't reach the Mac: allow 8772 too.")
                    label("exclamationmark.shield", "“This is not the Mac you paired”",
                          "Something else answered at the Mac's address, or the Mac has another key: it was erased or replaced, or someone made a new key on it. Nothing was sent. Check in the Tailscale app which machine has the address.")
                    label("arrow.counterclockwise", "Forget This Mac's Key",
                          "On the Machines screen, tap Edit on the Mac, then Forget This Mac's Key. Do it only when you know why the key changed. The Mac's next key is then learned anew.")
                } header: { Text("The Mac's key") }

                Section {
                    step(1, "Install Prosper on your Mac and enable Remote Terminal, or run dch serve on a Mac or Linux machine.")
                    step(2, "Install Tailscale on both the host and this device, signed into the same account.")
                    step(3, "On the Machines screen, enter the host's Tailscale name (e.g. my-mac.tailnet.ts.net) and tap Connect.")
                } header: { Text("Set up") }

                Section {
                    Link(destination: prosperURL) {
                        label("arrow.up.right.square", "Get Prosper for Mac", nil)
                    }
                    Link(destination: tailscaleURL) {
                        label("arrow.up.right.square", "Download Tailscale", nil)
                    }
                } header: { Text("Links") }
                footer: { Text("New here? Tap “Try the demo” on the Machines screen to explore a sample session with no setup.") }
            }
            .navigationTitle("How it works")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder private func label(_ icon: String, _ title: String, _ detail: String?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.tint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }

    @ViewBuilder private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)")
                .font(.caption.bold())
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(.tint))
            Text(text).font(.callout)
        }
    }
}

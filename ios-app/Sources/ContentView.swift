import SwiftUI

struct ContentView: View {
    @ObservedObject private var config = BridgeConfig.shared
    @ObservedObject private var session = BridgeSessionManager.shared
    @State private var showSetup = false
    @State private var reloadToken = UUID()
    @State private var draftHost = BridgeConfig.shared.hostUrl
    @State private var draftToken = BridgeConfig.shared.authToken

    var body: some View {
        ZStack(alignment: .top) {
            Color(red: 0.067, green: 0.075, blue: 0.094)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Compact native status strip showing real CallKit Lock-Screen readiness
                HStack(spacing: 8) {
                    Circle()
                        .fill(session.isConnected ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(session.statusSummary)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white.opacity(0.88))
                        .lineLimit(1)
                    Spacer()
                    Button {
                        reloadToken = UUID()
                        session.reconnect()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.white.opacity(0.8))
                            .padding(.horizontal, 6)
                    }
                    Button {
                        draftHost = config.hostUrl
                        draftToken = config.authToken
                        showSetup = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.white.opacity(0.8))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color.black.opacity(0.45))

                if config.authToken.isEmpty {
                    setupPromptView
                } else {
                    BridgeWebView(url: config.webAppUrl(), reloadToken: reloadToken)
                        .ignoresSafeArea(edges: .bottom)
                }
            }
        }
        .sheet(isPresented: $showSetup) {
            nativeSettingsSheet
        }
        .onAppear {
            if !config.authToken.isEmpty {
                session.start()
            }
        }
    }

    private var setupPromptView: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "phone.connection.fill")
                .font(.system(size: 52))
                .foregroundColor(.green)
            Text("SimBridge Native iOS")
                .font(.title2.bold())
                .foregroundColor(.white)
            Text("Kilit ekranında tam ekran arama, gerçek iPhone zil sesi ve titreşim için Note 8'deki Eşleştirme PIN'ini girin.")
                .font(.subheadline)
                .foregroundColor(.gray)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            VStack(spacing: 12) {
                TextField("https://192.168.43.1:8443", text: $draftHost)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(12)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(12)
                    .foregroundColor(.white)

                TextField("Note 8 Eşleştirme PIN'i", text: $draftToken)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(12)
                    .foregroundColor(.white)

                Button {
                    config.hostUrl = draftHost.isEmpty ? "https://192.168.43.1:8443" : draftHost
                    config.authToken = draftToken
                    reloadToken = UUID()
                    session.reconnect()
                } label: {
                    Text("Bağlan ve CallKit'i Aktifleştir")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(Color.green)
                        .foregroundColor(.black)
                        .cornerRadius(12)
                }
                .disabled(draftToken.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.horizontal, 24)
            Spacer()
        }
    }

    private var nativeSettingsSheet: some View {
        NavigationView {
            Form {
                Section(header: Text("Note 8 Köprü Bağlantısı")) {
                    TextField("Host URL", text: $draftHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Eşleştirme PIN'i", text: $draftToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section(
                    header: Text("Kilit Ekranında Çalma (Arka Plan)"),
                    footer: Text("Açıkken SimBridge ekran kilitliyken Note 8 ile yerel bağlantıyı canlı tutar; arama geldiği saniye iPhone tam ekran çalar ve titrer.")
                ) {
                    Toggle("Kilit Ekranı Arka Plan Dinleme", isOn: $config.keepAliveEnabled)
                        .onChange(of: config.keepAliveEnabled) { enabled in
                            if enabled {
                                BackgroundKeepAlive.shared.startIfEnabled()
                            } else {
                                BackgroundKeepAlive.shared.stop()
                            }
                        }
                }

                Section {
                    Button("Kaydet ve Yeniden Bağlan") {
                        config.hostUrl = draftHost.isEmpty ? "https://192.168.43.1:8443" : draftHost
                        config.authToken = draftToken
                        reloadToken = UUID()
                        session.reconnect()
                        showSetup = false
                    }
                    .foregroundColor(.green)
                }
            }
            .navigationTitle("Native iOS Ayarları")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Kapat") { showSetup = false }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

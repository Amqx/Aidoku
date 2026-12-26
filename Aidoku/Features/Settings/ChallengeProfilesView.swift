//
//  ChallengeProfilesView.swift
//  Aidoku
//
//  Created by Amqx on 12/26/26.
//

import SwiftUI

struct ChallengeProfilesView: View {
    @State private var profiles = ChallengeProfileManager.shared.profiles()
    @State private var selected = AppSettings.browse.challengeProfile.get()
    @State private var showImportSheet = false
    @State private var showImportFailAlert = false
    @State private var importError = ""

    var body: some View {
        List {
            Section {
                row(title: NSLocalizedString("NONE"), profile: "")
                ForEach(profiles, id: \.self) { profile in
                    row(title: profile, profile: profile)
                }
                .onDelete { offsets in
                    offsets.map { profiles[$0] }.forEach(remove)
                }
            } footer: {
                Text(NSLocalizedString("CHALLENGE_PROFILES_TEXT"))
            }

            Section {
                Button(NSLocalizedString("IMPORT_PROFILE")) {
                    showImportSheet = true
                }
            }
        }
        .navigationTitle(NSLocalizedString("CHALLENGE_PROFILES"))
        .sheet(isPresented: $showImportSheet) {
            DocumentPickerView(allowedContentTypes: [.zip]) { urls in
                guard let url = urls.first else { return }
                Task {
                    await importProfile(from: url)
                }
            }
            .ignoresSafeArea()
        }
        .alert(NSLocalizedString("CHALLENGE_PROFILE_IMPORT_FAIL"), isPresented: $showImportFailAlert) {
            Button(NSLocalizedString("OK"), role: .cancel) {}
        } message: {
            Text(importError)
        }
    }

    private func row(title: String, profile: String) -> some View {
        Button {
            select(profile)
        } label: {
            HStack {
                Text(title)
                Spacer()
                if selected == profile {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                }
            }
        }
        .foregroundStyle(.primary)
    }

    private func select(_ profile: String) {
        selected = profile
        AppSettings.browse.challengeProfile.set(profile)
        Task {
            await ChallengeSolver.shared.reset()
        }
    }

    private func remove(_ profile: String) {
        ChallengeProfileManager.shared.remove(profile)
        profiles.removeAll { $0 == profile }
        if selected == profile {
            select("")
        }
    }

    private func importProfile(from url: URL) async {
        do {
            let name = try await Task.detached {
                try ChallengeProfileManager.shared.importArchive(at: url)
            }.value
            withAnimation {
                profiles = ChallengeProfileManager.shared.profiles()
            }
            select(name)
        } catch {
            importError = error.localizedDescription
            showImportFailAlert = true
        }
    }
}

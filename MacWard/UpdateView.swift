import SwiftUI

struct UpdateView: View {
    let updates: AppUpdates
    static let privacy: LocalizedStringKey = "MacWard downloads a public version list from formulae.brew.sh and compares it on this Mac. It sends no installed app names, versions or device IDs. The site can see your IP address."

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !updates.enabled {
                introduction
            } else if updates.busy {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Checking app versions…")
                }.frame(maxWidth: .infinity, minHeight: 320)
            } else {
                results
            }
            Text("Version data from Homebrew Cask © Homebrew contributors (BSD-2-Clause).")
                .note(11).frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private var introduction: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.down.to.line").font(.system(size: 38)).foregroundStyle(Color.gold)
            Text("See which apps may have updates").font(.title2.bold())
            Text(Self.privacy).note(14).multilineTextAlignment(.center)
            VStack(spacing: 0) {
                fact("Does MacWard send my app list?", "No")
                Divider()
                fact("What can the site see?", "Your IP address")
                Divider()
                fact("How often does it download the list?", "Once a day at most · About 2 MB")
            }.card()
            Button("Enable app update checks") { updates.setEnabled(true) }
                .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
            Text("Off by default. You can turn it off in Settings at any time.").note(12)
        }.frame(maxWidth: 500).frame(maxWidth: .infinity, minHeight: 420)
    }

    private func fact(_ question: LocalizedStringKey, _ answer: LocalizedStringKey) -> some View {
        HStack {
            Text(question).fontWeight(.medium)
            Spacer()
            Text(answer).note().multilineTextAlignment(.trailing)
        }.padding(14)
    }

    @ViewBuilder private var results: some View {
        let groups = Dictionary(grouping: updates.rows, by: \.status)
        let store = groups[.store]?.count ?? 0
        let total = updates.rows.count - store
        if updates.count == nil {
            Label("Couldn’t verify app updates", systemImage: "questionmark.circle").fontWeight(.semibold)
            if let date = updates.validatedAt {
                Text("Last successful update: \(date.formatted(date: .abbreviated, time: .shortened)). Any results below use that list and may be out of date.").note()
            }
            if updates.expired && !updates.failed {
                Text("The version list is over two days old. Click “Check again” to refresh it.").note()
            } else if let retry = updates.retryAt, retry > .now {
                Text("You can try again after \(retry.formatted(date: .omitted, time: .shortened)).").note()
            } else {
                Text("Check your connection and try again.").note()
            }
        } else if let date = updates.validatedAt {
            HStack {
                Text("Public version list updated \(date.formatted(date: .abbreviated, time: .shortened))")
                Spacer()
                if total == 1 { Text("1 app checked") }
                else { Text("\(total) apps checked") }
            }.note()
            if groups[.newer] == nil && groups[.possible] == nil && total > (groups[.unknown]?.count ?? 0) {
                Text("No newer versions found for the apps we could compare.").fontWeight(.semibold)
            } else if total == 0 {
                Text("No other apps to compare in Applications.").note()
            }
        }
        if let items = groups[.newer] {
            section("Newer version in the list", items)
        }
        if let items = groups[.possible] {
            section("Possible updates — check in the app", items)
        }
        if groups[.notNewer] != nil || groups[.unknown] != nil {
            Text("Other results").fontWeight(.semibold)
            VStack(spacing: 0) {
                if let items = groups[.notNewer] {
                    folded("No newer version in the list", items)
                }
                if let items = groups[.unknown] {
                    if groups[.notNewer] != nil { Divider() }
                    folded("Unverified", items)
                }
            }.card()
        }
        if store > 0 && updates.count != nil {
            if store == 1 { Text("Check the App Store for 1 Apple or App Store app.").note() }
            else { Text("Check the App Store for \(store) Apple or App Store apps.").note() }
        }
        Text("MacWard doesn’t download or install app updates. Check for updates in each app.").note()
    }

    private func section(_ title: LocalizedStringKey, _ items: [AppComparison]) -> some View {
        VStack(spacing: 10) {
            HStack {
                Text(title).fontWeight(.semibold)
                Spacer()
                if updates.count != nil { Text(verbatim: "\(items.count)").note() }
            }
            rows(items).card()
        }
    }

    private func folded(_ title: LocalizedStringKey, _ items: [AppComparison]) -> some View {
        DisclosureGroup {
            rows(items)
        } label: {
            HStack {
                Text(title)
                Spacer()
                if updates.count != nil { Text(verbatim: "\(items.count)").note() }
            }
        }.padding(14)
    }

    private func rows(_ items: [AppComparison]) -> some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                if item.id != items.first?.id { Divider() }
                let name = displayPath((item.id as NSString).deletingPathExtension)
                HStack(spacing: 12) {
                    Text(verbatim: String(name.prefix(1))).fontWeight(.semibold)
                        .frame(width: 26, height: 26).foregroundStyle(Color.gold)
                        .background(Color.wash, in: RoundedRectangle(cornerRadius: 7)).accessibilityHidden(true)
                    Text(verbatim: name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(name)
                    Spacer(minLength: 4)
                    if !item.listed.isEmpty {
                        if item.status == .notNewer {
                            Text(verbatim: item.installed).note()
                        } else {
                            Text(verbatim: "\(item.installed) → \(item.listed)").note().multilineTextAlignment(.trailing)
                        }
                    }
                    if item.status == .newer { Text("Check for updates in the app").note(12) }
                    if item.status == .possible { Text("Name match only").note(12) }
                }.padding(.horizontal, 14).padding(.vertical, 10)
            }
        }
    }
}

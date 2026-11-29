import SwiftUI
import UIKit

struct FilesView: View {
    let session: DeviceSession
    @State private var importing = false
    @State private var newFolder = false
    @State private var folderName = ""
    @State private var pendingDelete: RemoteFile?
    @State private var renaming: RemoteFile?
    @State private var newName = ""
    @State private var shared: SharedFile?
    @State private var feedback = 0

    private var canWrite: Bool { ![.readOnly, .denied].contains(session.folderAccess) }

    var body: some View {
        List {
            Section { FilesPathHeader(path: session.currentPath, access: session.folderAccess, open: open) }
                .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))

            Section {
                if session.files.isEmpty {
                    Group {
                        if session.isLoadingFiles {
                            HStack { Spacer(); ProgressView("Loading…"); Spacer() }.padding(.vertical, 32)
                        } else {
                            ContentUnavailableView("Empty Folder", systemImage: "folder",
                                                   description: Text("Upload files or create a folder."))
                        }
                    }
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(session.files) { file in
                        Button { tap(file) } label: { FilesRow(file: file) }
                            .tint(.primary)
                            .swipeActions {
                                Button("Delete", systemImage: "trash") { pendingDelete = file }
                                    .tint(.red)
                                    .disabled(!canWrite)
                            }
                            .contextMenu { menu(for: file) }
                    }
                }
            } footer: {
                if !session.files.isEmpty {
                    Text("\(session.files.count) item\(session.files.count == 1 ? "" : "s")")
                }
            }
        }
        .listStyle(.insetGrouped)
        .task { await session.loadFiles() }
        .refreshable { await session.loadFiles() }
        .sensoryFeedback(.success, trigger: feedback)
        .sensoryFeedback(.selection, trigger: session.currentPath)
        .safeAreaInset(edge: .bottom) {
            if let clipboard = session.clipboard {
                FilesPasteBar(clipboard: clipboard, canPaste: canWrite, paste: paste) { session.clipboard = nil }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: session.clipboard)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    ForEach(FileLocation.allCases) { location in
                        Button(location.title, systemImage: location.symbol) { open(location.rawValue) }
                    }
                } label: { Label("Go To", systemImage: "folder.badge.gearshape") }
                Group {
                    Button("New Folder", systemImage: "folder.badge.plus") { folderName = ""; newFolder = true }
                    Button("Upload", systemImage: "square.and.arrow.up.on.square") { importing = true }
                }
                .disabled(!canWrite)
            }
        }
        .disabled(session.isBusy)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            perform { await session.upload(urls) }
        }
        .alert("New Folder", isPresented: $newFolder) {
            TextField("Name", text: $folderName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let name = folderName.trimmingCharacters(in: .whitespaces)
                perform { await session.createFolder(name) }
            }
        } message: {
            Text("Creates a folder in \(session.currentPath).")
        }
        .alert("Rename", isPresented: isPresent($renaming), presenting: renaming) { file in
            TextField("Name", text: $newName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                let name = newName.trimmingCharacters(in: .whitespaces)
                guard name != file.name else { return }
                perform { await session.rename(file, to: name) }
            }
        } message: { file in
            Text("Enter a new name for “\(file.name)”.")
        }
        .confirmationDialog(pendingDelete.map { "Delete “\($0.name)”?" } ?? "",
                            isPresented: isPresent($pendingDelete),
                            titleVisibility: .visible, presenting: pendingDelete) { file in
            Button("Delete", role: .destructive) { perform { await session.delete(file) } }
        } message: { file in
            Text(file.isDirectory ? "The folder and everything inside it will be permanently removed from the device." : "The file will be permanently removed from the device.")
        }
        .sheet(item: $shared) { FilesShareSheet(url: $0.url).ignoresSafeArea() }
    }

    @ViewBuilder
    private func menu(for file: RemoteFile) -> some View {
        if file.isDirectory {
            Button("Open", systemImage: "folder") { open(file.path) }
        } else {
            Button("Share", systemImage: "square.and.arrow.up") { share(file) }
        }
        Button("Copy Path", systemImage: "link") { UIPasteboard.general.string = file.path }
        Divider()
        Button("Copy", systemImage: "doc.on.doc") { session.clipboard = FileClipboard(file: file, operation: .copy) }
        Group {
            Button("Move", systemImage: "folder.badge.arrow.forward") { session.clipboard = FileClipboard(file: file, operation: .move) }
            Button("Rename", systemImage: "pencil") { newName = file.name; renaming = file }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = file }
        }
        .disabled(!canWrite)
    }

    private func perform(_ operation: @escaping () async -> Void) {
        Task {
            await operation()
            if session.error == nil { feedback += 1 }
        }
    }

    private func paste() {
        perform { await session.paste() }
    }

    private func isPresent<Value>(_ value: Binding<Value?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func open(_ path: String) {
        Task { await session.loadFiles(path) }
    }

    private func tap(_ file: RemoteFile) {
        file.isDirectory ? open(file.path) : share(file)
    }

    private func share(_ file: RemoteFile) {
        Task { if let url = await session.download(file) { shared = SharedFile(url: url) } }
    }
}

private struct SharedFile: Identifiable {
    let id = UUID()
    let url: URL
}

private struct FilesPathHeader: View {
    let path: String
    let access: FolderAccess
    let open: (String) -> Void

    private var crumbs: [(name: String, path: String)] {
        var result = [(name: "/", path: "/")]
        var current = ""
        for part in path.split(separator: "/") {
            current += "/\(part)"
            result.append((String(part), current))
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                upButton
                breadcrumbs
            }
            Label(access.label, systemImage: access.symbol)
                .font(.caption.weight(.medium))
                .foregroundStyle(access.tint)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(access.tint.opacity(0.12), in: Capsule())
                .contentTransition(.symbolEffect(.replace))
                .animation(.smooth, value: access)
        }
    }

    private var upButton: some View {
        Button { open(RemoteFile.parent(of: path)) } label: {
            Image(systemName: "chevron.up")
                .font(.body.weight(.semibold))
                .frame(width: 32, height: 32)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .disabled(path == "/")
        .accessibilityLabel("Up")
    }

    private var breadcrumbs: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(crumbs.enumerated()), id: \.offset) { index, crumb in
                        if index > 1 { Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary) }
                        Button(crumb.name) { open(crumb.path) }
                            .buttonStyle(.plain)
                            .font(.subheadline.weight(index == crumbs.count - 1 ? .semibold : .regular))
                            .foregroundStyle(index == crumbs.count - 1 ? Color.primary : Color.accentColor)
                            .id(index)
                    }
                }
            }
            .onAppear { proxy.scrollTo(crumbs.count - 1, anchor: .trailing) }
            .onChange(of: path) { proxy.scrollTo(crumbs.count - 1, anchor: .trailing) }
        }
    }
}

private extension FolderAccess {
    var tint: Color {
        switch self {
        case .unknown: .secondary
        case .readWrite: .green
        case .readOnly: .orange
        case .denied: .red
        }
    }
}

private struct FilesPasteBar: View {
    let clipboard: FileClipboard
    let canPaste: Bool
    let paste: () -> Void
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: clipboard.operation == .copy ? "doc.on.doc.fill" : "folder.fill.badge.arrow.forward")
                .foregroundStyle(.tint)
            Text("\(clipboard.operation.rawValue): \(clipboard.file.name)")
                .font(.subheadline.weight(.medium))
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Button("Cancel", action: cancel)
                .buttonStyle(.bordered)
            Button("Paste Here", action: paste)
                .buttonStyle(.borderedProminent)
                .disabled(!canPaste)
        }
        .controlSize(.small)
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal)
        .padding(.bottom, 8)
    }
}

private struct FilesRow: View {
    let file: RemoteFile

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: file.symbol, color: file.isDirectory ? .blue : .gray, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(file.name).lineLimit(1).truncationMode(.middle)
                    if file.isLink { Image(systemName: "arrow.turn.up.right").font(.caption2).foregroundStyle(.secondary) }
                }
                HStack(spacing: 6) {
                    if !file.isDirectory {
                        Text(file.size.bytes)
                    } else if let size = file.folderSize {
                        Text(size.bytes).transition(.opacity.combined(with: .scale(scale: 0.8, anchor: .leading)))
                    }
                    Text(file.modified)
                }
                .font(.caption).foregroundStyle(.secondary)
                .animation(.smooth, value: file.folderSize)
            }
            Spacer(minLength: 0)
            if file.isDirectory { Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
        }
        .contentShape(Rectangle())
    }
}

private struct FilesShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

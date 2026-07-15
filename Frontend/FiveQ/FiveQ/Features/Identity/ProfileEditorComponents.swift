import FiveQDesign
import PhotosUI
import SwiftUI
import UIKit

enum ProfileEditorValidation {
    static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isHandleValid(_ value: String) -> Bool {
        let handle = normalized(value)
        guard (3 ... 30).contains(handle.count) else { return false }
        return handle.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "_"
        }
    }

    static func isDisplayNameValid(_ value: String) -> Bool {
        let displayName = normalized(value)
        return !displayName.isEmpty && displayName.count <= 80
    }

    static func isBioValid(_ value: String) -> Bool {
        normalized(value).count <= 280
    }
}

struct ProfileEditorCard: View {
    @Binding var handle: String
    @Binding var displayName: String
    @Binding var bio: String
    @Binding var avatarJPEGData: Data?
    let avatarURL: URL?
    var showsPreview = true
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var isLoadingPhoto = false
    @State private var photoMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.large) {
            if showsPreview {
                preview
                Divider().overlay(FiveQColor.divider)
            }

            fieldLabel("Handle", systemImage: "at")
            TextField("your_handle", text: $handle)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textContentType(.username)
                .fiveQInputField()
                .accessibilityIdentifier("profile.handle")
            Text("3–30 letters, numbers, or underscores")
                .font(.caption)
                .foregroundStyle(handleMessageColor)
                .padding(.top, -FiveQSpacing.medium)

            fieldLabel("Display Name", systemImage: "person.text.rectangle")
            TextField("Your preferred name", text: $displayName)
                .textContentType(.name)
                .fiveQInputField()
                .accessibilityIdentifier("profile.displayName")

            HStack(alignment: .firstTextBaseline) {
                fieldLabel("Bio", systemImage: "text.quote")
                Spacer()
                Text("\(ProfileEditorValidation.normalized(bio).count)/280")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(bioMessageColor)
            }
            TextField("A little about you (optional)", text: $bio, axis: .vertical)
                .lineLimit(3 ... 6)
                .padding(.vertical, 12)
                .fiveQInputField()
                .accessibilityIdentifier("profile.bio")
        }
        .fiveQCard()
        .task(id: selectedPhoto) {
            await loadSelectedPhoto()
        }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
            HStack(spacing: FiveQSpacing.medium) {
                ZStack {
                    avatarPreview

                    if isLoadingPhoto {
                        Circle()
                            .fill(Color.black.opacity(0.32))
                            .frame(width: 68, height: 68)

                        ProgressView()
                            .tint(.white)
                    }

                    PhotosPicker(selection: $selectedPhoto, matching: .images) {
                        Color.clear
                            .frame(width: 68, height: 68)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isLoadingPhoto)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(
                        avatarIsSet ? "Change profile picture" : "Add profile picture"
                    )
                    .accessibilityHint("Opens the photo library")
                    .accessibilityIdentifier("profile.avatar.picker")
                }

                VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                    Text(ProfileEditorValidation.normalized(displayName).isEmpty
                        ? "Your Name"
                        : ProfileEditorValidation.normalized(displayName))
                        .font(.headline)
                        .foregroundStyle(FiveQColor.ink)
                    Text(previewHandle)
                        .font(.subheadline)
                        .foregroundStyle(FiveQColor.secondary)
                }
                Spacer(minLength: 0)
            }

            if let photoMessage {
                Text(photoMessage)
                    .font(.caption)
                    .foregroundStyle(FiveQColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .animation(.easeOut(duration: 0.2), value: displayName)
        .animation(.easeOut(duration: 0.2), value: handle)
    }

    private var avatarIsSet: Bool {
        avatarJPEGData != nil || avatarURL != nil
    }

    @ViewBuilder
    private var avatarPreview: some View {
        if let avatarJPEGData, let image = UIImage(data: avatarJPEGData) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 68, height: 68)
                .clipShape(.circle)
                .overlay(Circle().stroke(FiveQColor.divider, lineWidth: 1))
                .accessibilityLabel("Selected profile picture")
        } else {
            FiveQAvatar(
                imageURL: avatarURL,
                name: ProfileEditorValidation.normalized(displayName),
                size: 68
            )
        }
    }

    private func loadSelectedPhoto() async {
        guard let selectedPhoto else { return }
        isLoadingPhoto = true
        photoMessage = nil
        defer {
            isLoadingPhoto = false
            self.selectedPhoto = nil
        }
        do {
            guard let transfer = try await selectedPhoto.loadTransferable(
                type: TransferProfileImage.self
            ) else {
                photoMessage = "That photo was not available from iCloud."
                return
            }
            defer { try? FileManager.default.removeItem(at: transfer.url) }
            let data = try await Task.detached(priority: .userInitiated) {
                try ProfileImageProcessor.makeJPEG(from: transfer.url)
            }.value
            try Task.checkCancellation()
            avatarJPEGData = data
        } catch is CancellationError {
            return
        } catch {
            photoMessage = "5Q couldn’t prepare that photo. Choose a different image."
        }
    }

    private var previewHandle: String {
        let normalizedHandle = ProfileEditorValidation.normalized(handle)
        return normalizedHandle.isEmpty ? "@your_handle" : "@\(normalizedHandle)"
    }

    private var handleMessageColor: Color {
        handle.isEmpty || ProfileEditorValidation.isHandleValid(handle)
            ? FiveQColor.secondary
            : FiveQColor.danger
    }

    private var bioMessageColor: Color {
        ProfileEditorValidation.isBioValid(bio) ? FiveQColor.secondary : FiveQColor.danger
    }

    private func fieldLabel(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.caption.weight(.semibold))
            .foregroundStyle(FiveQColor.secondary)
            .textCase(.uppercase)
    }
}

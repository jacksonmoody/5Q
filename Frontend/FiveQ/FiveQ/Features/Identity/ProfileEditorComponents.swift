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
        return handle.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    static func isDisplayNameValid(_ value: String) -> Bool {
        let displayName = normalized(value)
        return !displayName.isEmpty && displayName.unicodeScalars.count <= 80
    }

    static func isBioValid(_ value: String) -> Bool {
        normalized(value).unicodeScalars.count <= 280
    }
}

struct ProfileEditorCard: View {
    @Binding var handle: String
    @Binding var displayName: String
    @Binding var bio: String
    @Binding var avatarJPEGData: Data?
    @Binding var isLoadingPhoto: Bool
    let avatarURL: URL?
    var onRemovePhoto: (() -> Void)? = nil
    var showsPreview = true
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var photoMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.large) {
            if showsPreview {
                preview
                Divider().overlay(FiveQColor.divider)
            }

            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                fieldLabel("Handle", systemImage: "at")
                TextField("your_handle", text: $handle)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.username)
                    .fiveQInputField()
                    .accessibilityIdentifier("profile.handle")
                Text("3–30 characters using A–Z, a–z, 0–9 or _")
                    .font(.caption)
                    .foregroundStyle(handleMessageColor)
            }

            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                fieldLabel("Display Name", systemImage: "person.text.rectangle")
                TextField("Your preferred name", text: $displayName)
                    .textContentType(.name)
                    .fiveQInputField()
                    .accessibilityIdentifier("profile.displayName")
                if !displayName.isEmpty && !ProfileEditorValidation.isDisplayNameValid(displayName) {
                    Text("Enter a name of up to 80 characters.")
                        .font(.caption)
                        .foregroundStyle(FiveQColor.danger)
                }
            }

            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                HStack(alignment: .firstTextBaseline) {
                    fieldLabel("Bio", systemImage: "text.quote")
                    Spacer()
                    Text("\(ProfileEditorValidation.normalized(bio).unicodeScalars.count)/280")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(bioMessageColor)
                }
                TextField("A little about you (optional)", text: $bio, axis: .vertical)
                    .lineLimit(3 ... 6)
                    .padding(.vertical, 12)
                    .fiveQInputField()
                    .accessibilityIdentifier("profile.bio")
            }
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
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "camera.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(FiveQColor.onAction)
                                .frame(width: 24, height: 24)
                                .background(FiveQColor.action, in: Circle())
                                .overlay(Circle().stroke(FiveQColor.surface, lineWidth: 2))
                                .accessibilityHidden(true)
                                .allowsHitTesting(false)
                        }

                    if isLoadingPhoto {
                        Circle()
                            .fill(Color.black.opacity(0.5))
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
                        .lineLimit(2)
                        .foregroundStyle(FiveQColor.ink)
                    Text(previewHandle)
                        .font(.subheadline)
                        .lineLimit(1)
                        .foregroundStyle(FiveQColor.secondary)
                }
                Spacer(minLength: 0)
            }

            if avatarIsSet, let onRemovePhoto {
                Button("Remove Photo", role: .destructive) {
                    avatarJPEGData = nil
                    photoMessage = nil
                    onRemovePhoto()
                }
                .font(.subheadline.weight(.medium))
                .disabled(isLoadingPhoto)
                .accessibilityIdentifier("profile.avatar.remove")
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

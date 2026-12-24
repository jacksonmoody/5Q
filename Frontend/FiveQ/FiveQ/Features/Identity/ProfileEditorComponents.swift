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

extension View {
    /// One arc for each question in a 5Q.
    nonisolated func profilePortraitRing() -> some View {
        padding(6)
            .overlay {
                ForEach(0 ..< 5, id: \.self) { index in
                    Circle()
                        .inset(by: 1.5)
                        .trim(from: 0, to: 0.177)
                        .stroke(
                            FiveQColor.action.opacity(0.48 + Double(index) * 0.13),
                            style: StrokeStyle(lineWidth: 3, lineCap: .round)
                        )
                        .rotationEffect(.degrees(Double(index) * 72 - 86))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

private extension View {
    func profileField() -> some View {
        padding(.horizontal, 14)
            .frame(minHeight: 50)
            .foregroundStyle(FiveQColor.ink)
            .background(FiveQColor.surface, in: .rect(cornerRadius: FiveQRadius.medium))
            .overlay {
                RoundedRectangle(cornerRadius: FiveQRadius.medium, style: .continuous)
                    .strokeBorder(FiveQColor.divider)
                    .allowsHitTesting(false)
            }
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
            }

            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                fieldLabel("Handle")
                HStack(spacing: 3) {
                    Text("@")
                        .foregroundStyle(FiveQColor.secondary)
                        .accessibilityHidden(true)
                    TextField("your_handle", text: $handle)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.username)
                        .accessibilityLabel("Handle")
                        .accessibilityIdentifier("profile.handle")
                }
                .profileField()
                Text("Use 3–30 letters, numbers or underscores.")
                    .font(.caption)
                    .foregroundStyle(handleMessageColor)
            }

            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                fieldLabel("Display name")
                TextField("Your preferred name", text: $displayName)
                    .textContentType(.name)
                    .profileField()
                    .accessibilityLabel("Display name")
                    .accessibilityIdentifier("profile.displayName")
                if !displayName.isEmpty && !ProfileEditorValidation.isDisplayNameValid(displayName) {
                    Text("Enter a name of up to 80 characters.")
                        .font(.caption)
                        .foregroundStyle(FiveQColor.danger)
                }
            }

            VStack(alignment: .leading, spacing: FiveQSpacing.small) {
                HStack(alignment: .firstTextBaseline) {
                    fieldLabel("Bio")
                    Spacer()
                    Text("\(ProfileEditorValidation.normalized(bio).unicodeScalars.count)/280")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(bioMessageColor)
                }
                TextField("A little about you (optional)", text: $bio, axis: .vertical)
                    .lineLimit(3 ... 6)
                    .padding(.vertical, 12)
                    .profileField()
                    .accessibilityLabel("Bio")
                    .accessibilityIdentifier("profile.bio")
            }
        }
        .task(id: selectedPhoto) {
            await loadSelectedPhoto()
        }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: FiveQSpacing.medium) {
            PhotosPicker(selection: $selectedPhoto, matching: .images) {
                HStack(spacing: FiveQSpacing.medium) {
                    avatarPreview
                        .overlay {
                            if isLoadingPhoto {
                                Circle().fill(.black.opacity(0.45))
                                ProgressView().tint(.white)
                            }
                        }
                        .profilePortraitRing()

                    VStack(alignment: .leading, spacing: FiveQSpacing.xSmall) {
                        Text(ProfileEditorValidation.normalized(displayName).isEmpty
                            ? "Your Name"
                            : ProfileEditorValidation.normalized(displayName))
                            .font(.system(.title2, design: .rounded, weight: .bold))
                            .lineLimit(2)
                            .foregroundStyle(FiveQColor.ink)
                        Text(previewHandle)
                            .font(.subheadline)
                            .lineLimit(1)
                            .foregroundStyle(FiveQColor.secondary)
                        Label(avatarIsSet ? "Change photo" : "Add photo", systemImage: "camera")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(FiveQColor.action)
                            .padding(.top, FiveQSpacing.xSmall)
                    }
                }
                .multilineTextAlignment(.leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(isLoadingPhoto)
            .accessibilityLabel(avatarIsSet ? "Change profile picture" : "Add profile picture")
            .accessibilityHint("Opens the photo library")
            .accessibilityIdentifier("profile.avatar.picker")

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
                .frame(width: 76, height: 76)
                .clipShape(.circle)
                .overlay(Circle().stroke(FiveQColor.divider, lineWidth: 1))
                .accessibilityLabel("Selected profile picture")
        } else {
            FiveQAvatar(
                imageURL: avatarURL,
                name: ProfileEditorValidation.normalized(displayName),
                size: 76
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

    private func fieldLabel(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(FiveQColor.ink)
    }
}

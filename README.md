# 5Q

5Q is a new social media platform for asking questions and responding with authentic video answers. Built with a SwiftUI client and a TypeScript/AWS backend.

## Repository Layout

- `Frontend/FiveQ`: Xcode project and local Swift packages.
- `Backend`: Production TypeScript Lambda and AWS CDK definitions.

## Creator music

The offline library lives in [FiveQ/Music](Frontend/FiveQ/FiveQ/Music). The initial collection contains 25 original instrumentals generated with Sound. Each file is a stereo AAC track in an M4A container.

To add a track, place a file you have permission to redistribute in that directory and add its UUID, title, genre and filename to [music-catalog.json](Frontend/FiveQ/FiveQ/Music/music-catalog.json). Keep existing IDs stable. Saved drafts use them to reopen the same recordings.

Preview and export use the same composition. The exported MP4 contains the mix, so only server-catalog tracks send a `musicTrackId` in the publish manifest. Run the bundled music and creator customization tests in Xcode to check the resources and inspect the two-answer export.

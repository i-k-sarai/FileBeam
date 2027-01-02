# Building iOS on your Mac

To publish, run the **Release** workflow on `main` with `publish_release` enabled.
It publishes the signed Android APK first. A separate iOS workflow builds the
unsigned IPA and adds it to that release. Android candidate runs skip the iOS
build. An unavailable Mac does not block subsequent Android releases.

To use your Mac:

1. In the repository, open **Settings → Actions → Runners → New self-hosted runner** and follow GitHub's macOS setup instructions.
2. Give the runner the label `filebeam-ios`. Keep the runner online when builds are needed.
3. Install Xcode and its command-line tools on the Mac, and make sure the iOS SDK and CocoaPods are available to the runner.
4. Under **Settings → Secrets and variables → Actions → Variables**, create `IOS_RUNNER_LABELS` with the JSON value below.

   `["self-hosted","macOS","filebeam-ios"]`

To return to GitHub-hosted macOS, remove `IOS_RUNNER_LABELS`. A job already
queued for your Mac needs the runner to come online or a new workflow run.

GitHub recommends self-hosted runners only for private repositories. If this
repository is public, consider keeping the hosted runner or using a dedicated
isolated Mac.

See [GitHub's runner setup guide](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/add-runners).

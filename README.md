# Mobile CI/CD

Push your code, and this tests, builds, signs and ships your Android and iOS apps from GitHub Actions. It works with Flutter, React Native (bare CLI), Expo, native Kotlin/Swift and KMP.

| You do this | This happens |
|---|---|
| Open a pull request | Tests run |
| Push to `develop` | `dev` goes to Firebase testers |
| Push to `staging` | `staging` goes to Play internal testing and TestFlight |
| Push a tag such as `v1.2.3` | `prod` waits for approval, then goes to Google Play as a draft and to App Store Connect, not yet submitted |

You set it up once, then add each app with one file.

**Contents:** [Before you start](#before-you-start) · [1. Publish this repo](#1-publish-this-repo) · [2. Add your app](#2-add-your-app) · [3. Android](#3-android-keys) · [4. iOS](#4-ios-keys) · [5. Firebase](#5-firebase) · [6. First run](#6-first-run) · [7. Lock down prod](#7-lock-down-prod) · [Daily use](#daily-use) · [Settings](#all-settings) · [Problems](#when-something-fails)

## Before you start

You need:

- A GitHub account, plus [Git](https://git-scm.com) and the [GitHub CLI](https://cli.github.com). Sign in with `gh auth login`.
- For Android: a Google Play developer account, and Java for the `keytool` command.
- For iOS: a paid Apple Developer account, and a Mac once, to create certificates.
- For test builds: a Firebase project.

Only doing Android? Delete every `ios_` line in `mobile.yml` and skip step 4. Only iOS? Delete every `android_` line and skip step 3.

Run the commands in Terminal on a Mac or Linux, or in Git Bash on Windows.

### Words used here

- **Toolkit repo:** this folder, once it is on GitHub. Your apps share it.
- **App repo:** where your app's code lives.
- **Environment:** one version of your app. `dev` is for developers, `staging` for final testing, `prod` for real users. Each has its own app ID, so all three can sit on one phone.
- **Secret:** a password or key stored in GitHub's settings, never in your code.
- **Signing:** proving that an app really comes from you. Google and Apple refuse unsigned apps.
- **Tag:** a name such as `v1.2.3` stuck on one version of your code.

## 1. Publish this repo

Run this inside this folder, the one with `README.md` in it:

```bash
git init -b main
git add .
git commit -m "Mobile CI/CD"
gh repo create mobile-cicd --public --source=. --push
```

It holds no secrets, so public is fine. To keep it private, see [Private toolkit repo](#private-toolkit-repo).

Next, lock the tool versions. Prod refuses to build without this:

```bash
gh workflow run lock-tools.yml
sleep 15
gh run watch "$(gh run list --workflow lock-tools.yml --limit 1 --json databaseId -q '.[0].databaseId')"
gh run download "$(gh run list --workflow lock-tools.yml --limit 1 --json databaseId -q '.[0].databaseId')" -n Gemfile.lock -D ci
git add ci/Gemfile.lock
git commit -m "Lock tool versions"
git tag v1
git push origin main v1
```

Now print the two values your apps need, and keep them:

```bash
gh repo view --json owner -q .owner.login   # YOUR_ORG
git rev-parse v1                            # FULL_COMMIT_SHA
```

## 2. Add your app

In your **app's** repo:

1. Copy `examples/mobile.yml` from here to `.github/workflows/mobile.yml`.
2. Fill in the two values from step 1:

   ```bash
   sed -i.bak -e 's/YOUR_ORG/your-github-name/' -e 's/FULL_COMMIT_SHA/the-long-commit-id/' .github/workflows/mobile.yml
   rm .github/workflows/mobile.yml.bak
   ```

3. Open the file and replace the app IDs, the Apple team ID, the Firebase app IDs and the `vars` with yours.
4. Make sure your lockfile is committed (`package-lock.json`, `yarn.lock`, `pnpm-lock.yaml` or `pubspec.lock`).
5. Add these lines to `.gitignore`:

   ```
   *.keystore
   !debug.keystore
   *.p8
   play-key.json
   firebase-key.json
   .env
   .mobile-ci-cache/
   build-output/
   ```

6. Create the three environments:

   ```bash
   for e in dev staging prod; do gh api -X PUT "repos/{owner}/{repo}/environments/$e" >/dev/null; done
   ```

**React Native:** commit the `android/` and `ios/` folders. To read `vars` in your code, install `react-native-config`, keep `env_file: .env`, and use `Config.API_URL`.

**Flutter:** `vars` arrive as Dart defines. Read them with `String.fromEnvironment('API_URL')`.

**Expo:** `vars` are set as environment variables during the build. Names starting with `EXPO_PUBLIC_` reach your code. Read the others in `app.config.js`.

Run the commands in steps 3 to 5 inside the app repo too. Each `gh secret set` stores one secret for one environment, and GitHub never shows it again. Keep your own copy of every key and password in a password manager.

## 3. Android keys

**Create the upload key.** If your app is already on Google Play, use its existing upload key instead.

```bash
keytool -genkeypair -v -keystore upload.keystore -alias upload -keyalg RSA -keysize 2048 -validity 10000
```

**Save it.** For each environment, the last two commands ask for the password you just chose:

```bash
for e in dev staging prod; do
  base64 < upload.keystore | tr -d '\n' | gh secret set ANDROID_KEYSTORE_BASE64 --env $e
  gh secret set ANDROID_KEY_ALIAS --env $e --body upload
  gh secret set ANDROID_KEYSTORE_PASSWORD --env $e
  gh secret set ANDROID_KEY_PASSWORD --env $e
done
```

**Connect Google Play:**

1. In [Play Console](https://play.google.com/console), create an app for each application ID that goes to Play (staging and prod).
2. In [Google Cloud](https://console.cloud.google.com), create a project, turn on the **Google Play Android Developer API**, create a service account, and download a JSON key for it.
3. In Play Console > Users and permissions, invite the service account's email address and let it release your apps.
4. Save the key:

   ```bash
   for e in staging prod; do gh secret set PLAY_SERVICE_ACCOUNT_JSON --env $e < play-key.json; done
   ```

Delete `play-key.json` from your computer once it is saved.

**The first upload to each Play app must be done by hand**, because Google's API can't do it. Run the workflow once for that environment. The upload fails, but the signed `.aab` is saved on the run's page under Artifacts. Upload that file in Play Console, and later runs work by themselves.

## 4. iOS keys

1. In the [Apple Developer portal](https://developer.apple.com/account/resources), create an App ID for each bundle ID. Turn on the capabilities your app uses, such as push notifications.
2. In [App Store Connect](https://appstoreconnect.apple.com), create an app for staging and one for prod.
3. For `dev` through Firebase, register your test iPhones under Devices. Test builds only install on registered phones.
4. Create a new, empty **private** GitHub repo for the certificates:

   ```bash
   gh repo create ios-certificates --private
   ```

5. On a Mac, in this toolkit's `ci` folder, create the certificates and profiles. It asks for your Apple ID and a new password: that password is `MATCH_PASSWORD`. Use your own bundle IDs:

   ```bash
   cd ci && bundle install
   bundle exec fastlane match adhoc    --git_url https://github.com/YOUR_ORG/ios-certificates --app_identifier com.acme.app.dev
   bundle exec fastlane match appstore --git_url https://github.com/YOUR_ORG/ios-certificates --app_identifier com.acme.app.staging,com.acme.app
   ```

6. On GitHub, create a fine-grained token with read-only **Contents** access to `ios-certificates` only.
7. In App Store Connect > Users and Access > Integrations, create a team key with the **App Manager** role. Download the `.p8` file, and note the key ID and issuer ID.
8. Save everything, from the app repo:

   ```bash
   for e in dev staging prod; do
     gh secret set MATCH_GIT_URL --env $e --body https://github.com/YOUR_ORG/ios-certificates
     gh secret set MATCH_PASSWORD --env $e
     printf '%s' 'your-github-name:the-token' | base64 | tr -d '\n' | gh secret set MATCH_GIT_BASIC_AUTHORIZATION --env $e
   done
   for e in staging prod; do
     gh secret set APP_STORE_CONNECT_KEY_ID --env $e
     gh secret set APP_STORE_CONNECT_ISSUER_ID --env $e
     base64 < AuthKey_XXXX.p8 | tr -d '\n' | gh secret set APP_STORE_CONNECT_KEY_BASE64 --env $e
   done
   ```

**Widgets and other extensions** need their own bundle ID. Include it in the `match` commands and list it under `ios_extension_targets`.

## 5. Firebase

1. In [Firebase](https://console.firebase.google.com), add your Android and iOS `dev` apps. Copy each App ID into `mobile.yml`.
2. Open App Distribution and create a tester group. Its name goes in `tester_groups`.
3. Create a service account with the **Firebase App Distribution Admin** role, download its JSON key, and save it:

   ```bash
   gh secret set FIREBASE_SERVICE_ACCOUNT_JSON --env dev < firebase-key.json
   ```

   Then delete `firebase-key.json` from your computer.

If your app itself uses Firebase and you don't commit its config files, save them too:

```bash
base64 < google-services.json | tr -d '\n' | gh secret set GOOGLE_SERVICES_JSON_BASE64 --env dev
base64 < GoogleService-Info.plist | tr -d '\n' | gh secret set GOOGLE_SERVICE_INFO_PLIST_BASE64 --env dev
```

React Native apps also need `ios_google_service_info_path`, such as `ios/MyApp/GoogleService-Info.plist`.

## 6. First run

Commit `mobile.yml` to your app's default branch, then:

```bash
gh workflow run mobile.yml -f environment=dev
sleep 15
gh run watch
```

Or on GitHub: Actions > Mobile > Run workflow > dev. A red step says what is wrong, and [When something fails](#when-something-fails) covers the common ones.

When `dev` works, do the same with `environment=staging`.

## 7. Lock down prod

Do this before you add real prod secrets. Anyone who can edit workflow files can otherwise get around the approval.

- [ ] Two-factor sign-in is on for everyone with access.
- [ ] `main` is protected in both repos: a pull request and a review are required (Settings > Rules).
- [ ] Only release managers can create `v*` tags, in both repos (Settings > Rules > New tag ruleset).
- [ ] The `prod` environment only accepts `v*` tags (Settings > Environments > prod > Deployment branches and tags).
- [ ] Prod secrets are in the `prod` environment only, not in repository secrets.
- [ ] Required reviewers are set on `prod`, if your plan has them.
- [ ] Dependabot and secret scanning are on (Settings > Advanced Security).
- [ ] You know who replaces the keys, yearly and at once when someone leaves.

## Daily use

**Ship to testers:** push to `develop` or `staging`.

**Release to prod:**

```bash
git checkout main && git pull
git tag v1.2.3
git push origin v1.2.3
```

If you have required reviewers, approve the run when GitHub asks: once before building and once before shipping. If not, approve it by hand:

```bash
gh workflow run mobile.yml --ref v1.2.3 -f environment=prod -f approved=true
```

Then press the final button yourself in Play Console and App Store Connect.

**Release automatically to users** once you trust it: set `android_release_status: completed` and `ios_submit_for_review: true`.

**Release to a few users first:** set `android_release_status: inProgress` and `android_rollout: "0.1"`.

**Update this toolkit:** commit your change here, then create and push a new tag such as `v2`. Put the new commit ID from `git rev-parse v2` in each app's `mobile.yml`.

## Secrets at a glance

| Secret | dev | staging | prod | From step |
|---|---|---|---|---|
| `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD` | Yes | Yes | Yes | 3 |
| `PLAY_SERVICE_ACCOUNT_JSON` | | Yes | Yes | 3 |
| `MATCH_GIT_URL`, `MATCH_PASSWORD`, `MATCH_GIT_BASIC_AUTHORIZATION` | Yes | Yes | Yes | 4 |
| `APP_STORE_CONNECT_KEY_ID`, `APP_STORE_CONNECT_ISSUER_ID`, `APP_STORE_CONNECT_KEY_BASE64` | | Yes | Yes | 4 |
| `FIREBASE_SERVICE_ACCOUNT_JSON` | Yes | | | 5 |
| `GOOGLE_SERVICES_JSON_BASE64`, `GOOGLE_SERVICE_INFO_PLIST_BASE64` | Optional | Optional | Optional | 5 |
| `APP_ENV_BASE64` (extra lines for `env_file`) | Optional | Optional | Optional | |
| `TOOLKIT_TOKEN` | Only if this repo is private | | | |

Anything in `vars` or `APP_ENV_BASE64` ships inside the app, where users can read it. Never put server secrets there.

## All settings

Everything you can write under `with:` in `mobile.yml`.

**What to run**

| Input | What it does | Default |
|---|---|---|
| `environment` | Environment name, such as dev, staging or prod. Also selects the GitHub environment whose secrets are used |  |
| `platform` | all, android or ios | `all` |
| `action` | deploy, build (no upload) or check (tests only) | `deploy` |
| `approved` | Approves a protected environment. Only counts on a manual run | `false` |
| `require_approval` | auto (on unless the name is dev, test, qa, staging or similar), true or false | `auto` |
| `allowed_refs` | Only build from these, such as tag:v*, branch:main |  |

**App**

| Input | What it does | Default |
|---|---|---|
| `stack` | auto, flutter, react-native, expo, native or kmp | `auto` |
| `working_directory` | App folder, for monorepos | `.` |
| `version` | auto (from v1.2.3 git tags) or a fixed 1.2.3 | `auto` |
| `tag_match` | Which git tags hold the version, such as mobile-v* |  |
| `build_number` | timestamp or ci | `timestamp` |
| `build_number_offset` | Raise if the stores already hold higher build numbers | `0` |
| `vars` | Public app settings, one NAME=value per line |  |
| `env_file` | Where to write vars plus APP_ENV_BASE64, such as .env |  |
| `checks` | Test commands, one per line. Empty uses the defaults for the stack |  |
| `tester_groups` | Firebase or external TestFlight groups, comma separated |  |

**Android (skipped without android_application_id)**

| Input | What it does | Default |
|---|---|---|
| `android_application_id` | Such as com.acme.app |  |
| `android_distribute` | firebase, play or none. Empty: firebase if android_firebase_app_id is set, else play |  |
| `android_firebase_app_id` | Firebase app ID |  |
| `android_track` | Play track. Empty: production for prod, else internal |  |
| `android_release_status` | draft, completed, inProgress or halted | `draft` |
| `android_rollout` | Share of users, such as 0.1, with inProgress |  |
| `android_flavor` | Gradle product flavor, if you use them |  |
| `android_build_type` | Gradle build type | `release` |
| `android_module` | Gradle app module. Empty: detected |  |
| `android_artifact` | apk or aab. Empty: aab for play, else apk |  |
| `android_google_services_path` | Where to restore google-services.json. Empty: detected for Flutter and React Native |  |

**iOS (skipped without ios_bundle_id)**

| Input | What it does | Default |
|---|---|---|
| `ios_bundle_id` | Such as com.acme.app |  |
| `ios_team_id` | Apple team ID. Required for iOS |  |
| `ios_distribute` | firebase, testflight, app_store or none. Empty: firebase if ios_firebase_app_id is set, app_store for prod, else testflight |  |
| `ios_firebase_app_id` | Firebase app ID |  |
| `ios_scheme` | Xcode scheme. Empty: detected |  |
| `ios_configuration` | Xcode configuration | `Release` |
| `ios_target` | App target. Empty: detected |  |
| `ios_extension_targets` | Widgets and other extensions, one Target=bundle.id per line |  |
| `ios_submit_for_review` | Submit to App Review after uploading | `false` |
| `ios_uses_non_exempt_encryption` | true or false, to answer the Apple encryption question |  |
| `ios_google_service_info_path` | Where to restore GoogleService-Info.plist. Empty: detected for Flutter |  |

**Tools and runners**

| Input | What it does | Default |
|---|---|---|
| `flutter_version` | Exact version. Channels such as stable work outside protected environments | `3.50.4` |
| `node_version` | Exact or major version | `24.24.0` |
| `java_version` | Major version | `17` |
| `xcode_version` | Such as 26.6. Empty: the default on the runner |  |
| `linux_runner` | Runner label | `ubuntu-24.04` |
| `macos_runner` | Runner label | `macos-26` |

## How your keys are protected

Each platform is built and signed on separate machines:

| Job | Runs your app's code and packages | Holds signing and store keys |
|---|---|---|
| Checks | Yes | No |
| Check secrets | No | Yes |
| Build | Yes. Uses a throwaway key | No |
| Sign and ship | No | Yes |

So a malicious package can't read your keys. It could still change the app being built, so review dependency updates and keep lockfiles committed.

Before upload, the last job checks the app ID, version, signing certificate and iOS capabilities.

## Who can release prod

Every environment needs a person's approval unless it is called dev, development, test, testing, qa, uat, staging, stage, preview, sandbox, internal, demo or local. Set `require_approval` to change that. Approval covers builds that aren't uploaded too.

- **With required reviewers** on the GitHub environment, the run pauses twice: before building and before shipping. Private repos need GitHub Enterprise for this.
- **Without them**, a tag is held. Start a manual run on that tag and tick "approved".

Protected builds also refuse unlocked tools and never use a cache.

The settings in [step 7](#7-lock-down-prod) matter as much as this code.

## When something fails

| What you see | What to do |
|---|---|
| `Missing secrets` or `Unusable secrets` | Add or re-encode the ones it names |
| A build failed halfway | Re-run failed jobs |
| Upload failed | Check the store first, because it may have accepted the build. If not, re-run failed jobs. If it says the version was already used, re-run all jobs to get a new build number. The signed build is in the run's artifacts, for 1 day for prod and 7 days otherwise |
| `Gemfile.lock is missing` | Run the Lock tool versions workflow in the toolkit repo |
| `lost these capabilities` | Enable them on the App ID in Apple's portal, then renew the profile with match |
| `Built the wrong app identity` | Your Gradle files override the app ID or version |
| `need their own bundle ID and profile` | List widgets and other extensions in `ios_extension_targets` |
| Play says the version code is too low | Raise `build_number_offset` |
| Nothing ran after a tag | GitHub ignores tags when more than three are pushed at once. Tags pushed by another workflow using its default token don't start runs either |
| A bad version is live | Stores can't roll back. Halt the rollout in Play Console or pause the phased release in App Store Connect, then ship a fix with a higher tag |

## Versions

A `v1.2.3` tag builds 1.2.3. Other builds use the next patch (1.2.4), or the same number after a pre-release tag like `v2.0.0-rc1`. Build numbers come from the clock when the build starts. If an approval waits while a newer build ships, re-run all jobs. With `build_number: ci`, re-running a job reuses the same number.

## Private toolkit repo

1. In this repo: Settings > Actions > General > Access, allow your other repos to use it.
2. Create a fine-grained token with read-only **Contents** access to this repo only.
3. In each app repo: `gh secret set TOOLKIT_TOKEN`

## Other CI systems

`.gitlab-ci.yml`, `bitbucket-pipelines.yml` and `codemagic.yaml` run the same scripts. Copy the one you need plus `ci/` and `mobile-ci.yml` into the app repo, set the same secret names, and edit `mobile-ci.yml`. Add `.mobile-ci-cache/`, `build-output/` and `mobile-child.yml` to `.gitignore`.

- **GitLab**: builds and signs in separate jobs, like GitHub. Scope the signing and store variables to their environments, or the build job can see them. Leave `APP_ENV_BASE64` and any `secret_files` variables unscoped, because the build needs them. Hosted Macs need Premium or Ultimate, or register your own.
- **Bitbucket**: iOS needs your own Mac as a runner, with Ruby 3+.
- **Codemagic**: put secrets in a variable group called `mobile_ci`, and match the environment list in `codemagic.yaml` to yours.
- **Anything else**: set `MOBILE_CI_EVENT` and `MOBILE_CI_REF`, then run `bash ci/run.sh checks android ios`.

Bitbucket, Codemagic and other single-machine setups are weaker: keys are kept out of the build's environment, but a determined malicious package on the same machine could still reach them. Prefer GitHub or GitLab for prod. The Android SDK must already be installed on the machine.

There, a secret named `PROD_ANDROID_KEY_ALIAS` wins over `ANDROID_KEY_ALIAS` for `prod`.

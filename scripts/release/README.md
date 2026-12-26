# Making a download

`make_release.py` turns the current commit into a disk image that a stranger's Mac opens without a warning about an unknown developer. It publishes nothing.

You need, once:

1. All of Xcode, not only the Command Line Tools. Open it once, so that it can finish setting itself up.
2. [XcodeGen](https://github.com/yonaskolb/XcodeGen), for example with `brew install xcodegen`.
3. A paid Apple Developer Program membership.
4. A **Developer ID Application** certificate in your login keychain, with its private key. An Apple Development certificate doesn't work for downloads.
5. A notarytool profile in the keychain. Run `xcrun notarytool store-credentials` and answer its questions there, so the password is in no file and no command.

The Python that macOS brings is new enough. You need the internet each time: the build fetches two packages, and Apple's check is online.

Then, from a checkout with everything committed:

```sh
export ORBIT_SIGN_IDENTITY="Developer ID Application: …"   # or the certificate's SHA-1
export ORBIT_NOTARY_PROFILE="…"
scripts/release/make_release.py --out ~/orbit-release        # says what it would do
scripts/release/make_release.py --out ~/orbit-release --go   # does it
```

Before it builds or makes a folder, it looks whether all of this is there, and signs in to Apple's notary service once. If something is missing, it says what.

The two files in the new folder are the download and its checksum. They are there only if every check passed. The `work` folder holds the steps between, and Apple's reasons if it said no. Look at a finished download again with `--check FILE.dmg`.

The script never prints the identity, the team or the profile. The signed app itself does show the developer's name and team to anyone who looks: that's how Developer ID works.

Test it without a certificate, with stand-ins for Apple's tools:

```sh
python3 -m unittest discover -s scripts -p 'test_make_release.py'
```

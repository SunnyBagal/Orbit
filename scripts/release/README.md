# Making a download

`make_release.py` turns the current commit into a disk image that a stranger's Mac opens without a warning about an unknown developer. It publishes nothing.

You need, once:

1. A paid Apple Developer Program membership.
2. A **Developer ID Application** certificate in your login keychain. An Apple Development certificate doesn't work for downloads.
3. A notarytool profile in the keychain. Run `xcrun notarytool store-credentials` and answer its questions there, so the password is in no file and no command.

Then, from a checkout with everything committed:

```sh
export ORBIT_SIGN_IDENTITY="Developer ID Application: …"   # or the certificate's SHA-1
export ORBIT_NOTARY_PROFILE="…"
scripts/release/make_release.py --out ~/orbit-release        # says what it would do
scripts/release/make_release.py --out ~/orbit-release --go   # does it
```

The two files in the new folder are the download and its checksum. They are there only if every check passed. The `work` folder holds the steps between, and Apple's reasons if it said no. Look at a finished download again with `--check FILE.dmg`.

The script never prints the identity, the team or the profile. The signed app itself does show the developer's name and team to anyone who looks: that's how Developer ID works.

Test it without a certificate, with stand-ins for Apple's tools:

```sh
python3 -m unittest discover -s scripts -p 'test_make_release.py'
```

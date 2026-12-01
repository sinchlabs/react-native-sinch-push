# E2EE test vector pin

The iOS and Android E2EE suites read `vectors.v1.json` from this checkout. This fixture contains synthetic test vectors and is excluded from the npm package.

- SHA-256: `26ba5ea738209dec53bae0a3dcf24c98c40994a67227407cdcf93667f5d62aae`
- When refreshing the fixture, update the hash and run `npm run test:ios` and `npm run test:android`. The Android instrumented test asset task also verifies the hash.

// Test-only customJwt configuration using an inline RS256 public JWKS data URI.
// Allows end-to-end authentication tests against the local open-source Convex
// backend with zero external network dependencies.
const TEST_JWKS_DATA_URI =
  "data:application/json;base64,eyJrZXlzIjpbeyJrdHkiOiJSU0EiLCJuIjoiemtZVEtWRXJ3M2VrMkFlRGxaWnlxSFYxOUljdHd1TEhVX25qZVNuN1c0d19SUFdwcWJWX0w1dlppR2VHYmpmczEtZzBCZWc0QzZjVDVQMS1JV08tWmhzRkhwNGlqVmdNVWhUcm5OZWtwNmJfczhWLXhNcHRUbzJaWElFT25ENTBPdkRiQUhYT2NVZjZtM0tYY3hWX3dJbmZXYXRaaWl0QzZYcEltWlctSTNxRE1Ua24xNFJtZzhaSGs3bnp3d2tFTHFZRGdJSlliRkpXaXZ1a3JuZ2gyeEVNRmFCMERCLTgyb0VPVkxTQVFfLWQ5eDYwRTBSdHZ6WXhpMGozSm8xclhPRFpPZUNIYjRaTnlPQXE0V0MtUFBSZndCdHNDMUZ5aVV6WWI1SEFnbjdDQ3JnWEk1VzZhZTFneEhvcUNfcjN1TTZrRTBwT2VWZnNRUVZKdjBHNnp3IiwiZSI6IkFRQUIiLCJraWQiOiJjb252ZXhraXQtdGVzdC1rZXktMSIsImFsZyI6IlJTMjU2IiwidXNlIjoic2lnIn1dfQ==";

export default {
  providers: [
    {
      type: "customJwt" as const,
      issuer: "https://test.convexkit.local",
      applicationID: "convexkit-tests",
      jwks: TEST_JWKS_DATA_URI,
      algorithm: "RS256" as const,
    },
  ],
};

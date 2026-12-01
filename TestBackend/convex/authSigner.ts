"use node";

import crypto from "node:crypto";
import { v } from "convex/values";
import { action } from "./_generated/server";

// Test-only private key matching the public JWKS in auth.config.ts.
const TEST_PRIVATE_PEM_BASE64 =
  "LS0tLS1CRUdJTiBQUklWQVRFIEtFWS0tLS0tCk1JSUV2UUlCQURBTkJna3Foa2lHOXcwQkFRRUZBQVNDQktjd2dnU2pBZ0VBQW9JQkFRRE9SaE1wVVN2RGQ2VFkKQjRPVmxuS29kWFgwaHkzQzRzZFQrZU41S2Z0YmpEOUU5YW1wdFg4dm05bUlaNFp1Tit6WDZEUUY2RGdMcHhQawovWDRoWTc1bUd3VWVuaUtOV0F4U0ZPdWMxNlNucHYrenhYN0V5bTFPalpsY2dRNmNQblE2OE5zQWRjNXhSL3FiCmNwZHpGWC9BaWQ5WnExbUtLMExwZWtpWmxiNGplb014T1NmWGhHYUR4a2VUdWZQRENRUXVwZ09BZ2xoc1VsYUsKKzZTdWVDSGJFUXdWb0hRTUg3emFnUTVVdElCRC81MzNIclFUUkcyL05qR0xTUGNtald0YzROazU0SWR2aGszSQo0Q3JoWUw0ODlGL0FHMndMVVhLSlROaHZrY0NDZnNJS3VCY2psYnBwN1dERWVpb0wrdmU0enFRVFNrNTVWK3hCCkJVbS9RYnJQQWdNQkFBRUNnZ0VBRFVnYmVyNXB3WGtiaWFJWTVHY0pYMG5LUEdKVWlDY1VWa0ZuQVY4UDBCUzgKakMycDdOaXRaYWVLS2JZZmIwc0s1UzlqNDNvbU1GczVOT0Rub0FjWDlEaksxY094T05yOFZzVlhFeG5GZ0lWZAp2ZVJsRUdSeVc2dW9FM25uTXNOSXRrb3Zrbkl1RysyRkRaWk5lZEVKWnFDRXNQV1BXeml1NHh3SEZGczlJTWs5CjVzaFZDbmdyNDl5d2JPLzJCRlpuTUVXQi9pZXRtLzdyQkxPckJlMm5uOXZIc3oyUTZST0djbDlFaDB6bWtJM3IKbS96cEhSS2NLTm1ERmRhQ2dhVWUxbVZuWEk0RmRhYVlMcDJxUG1pQlptMWRPeTdrcWZVOXRXdStHdGVXVjRwQwpZS3RqOWxOK1ZNOE5pdHFlTWw1ZkhmNWE1eFcrQ2owYTkvRXJBTTZsb1FLQmdRRHRJQXFSSjFLNm9XVFZ0bVFVCjNRM2tLTmdjL25xY282VzRoVHFaYVZpd3ZhZ0x1UTFreFd1QkZOSVZXM1ZkL0Y4bE5SenVKaW5BS0dkWGpvSDMKdFprUThHUkhkTnBBZUtueGVYdEFaUXlzZlhZZFZsTEtvT214TmpMZUszWFpLQmtPdjRVNFV2WHJHQU1FYjFoNQptNGFscFJ3YWwwbmVNRmhuSzd2NXk2OHhyd0tCZ1FEZXNWM0J5SCtCRW9ZN041Zk1EYmpUWnJJd3ZqWGs5Sk1UCmVYa2NadnZickhuc2M2d0k1Y3RPSzVsc0JicFZsZTFkclJOemUzUUxpdlVuNXRJVUsySWI2QlFvYW1xL3lreGoKNjhwQnVwalF2Nk9SeUJUUTRyaStnUUlmelpEM3R3N3NPNmJuK1BNVm42QWF3aU4wbjU0emY5aWZEZ1FIMGRJOQppNGxCNnozdzRRS0JnR0dad1orelh0TGdvVjl4dmtuMEhzYWRwUzV4OUVmSzkrZzJOa04wNEFPSFhNYk9lVnZVCkFvYlQ2aERPWDBXN0hmSnpwUi9FNTRSblhQbmw5MHJkSFU2aWs3UHh2ZSt4ZXNtZ3BnR0FWaklkUmVPWFoyWnQKeXlLYzIxMGs2RkhrdGtPaXd4UEcyZC9WTjFDNC8rSzJDRHJmOWV4Zi94Q01ONmJua215ajBNMlRBb0dBU2lUTApqb1Z1ems2WW1vYTc1NWg1L1Fpb00wcGhMMFd1NGtFRGJjMXI5WXZMWEVwMjhNOXhqU2srLzVRNG9kNDFGWWRXCmZwQ1A1bmZ4ZjhOK0ZuRUxUVGRMM3RqdmljT1ZBMyt4NjRodzhLK2RpaUFQcml5T1RmOHQ4ZUREYjNablpZZkcKM2wwb3NmNWZsQWtuUE9FWUR4VjF6aDhnZ0duL2tiWXZrTjc5MUlFQ2dZRUFvWGluam96ay82WGYydkJVNVQ0NQpELyt2dlQ3dDBEQ1ZPYnA1UlFCUzJYSTZWbGtUL3MrMVk1Y0kwQUVWOHNETWlDai9iYkhtSkRzN3lCMnJueUlICnp4MTdCQTcxM1owSkgreXZoYTNuM0JXZWFaYWNQTzNKMmx3UmVZbXd0NWxTbkJUNmVmK1RBWnJGTVBJOWUyQUEKNzM2emZFYzJOR3RvVko5UEZ1b0NPeHM9Ci0tLS0tRU5EIFBSSVZBVEUgS0VZLS0tLS0K";

function base64url(input: string | Buffer): string {
  return Buffer.from(input)
    .toString("base64")
    .replace(/=/g, "")
    .replace(/\+/g, "-")
    .replace(/\//g, "_");
}

export const signTestToken = action({
  args: {
    subject: v.string(),
    name: v.optional(v.string()),
    expiresInSeconds: v.optional(v.number()),
  },
  returns: v.string(),
  handler: async (_ctx, { subject, name, expiresInSeconds }) => {
    const now = Math.floor(Date.now() / 1000);
    const header = {
      alg: "RS256",
      typ: "JWT",
      kid: "convexkit-test-key-1",
    };
    const payload: Record<string, unknown> = {
      iss: "https://test.convexkit.local",
      aud: "convexkit-tests",
      sub: subject,
      iat: now,
      exp: now + (expiresInSeconds ?? 300),
    };
    if (name !== undefined) {
      payload.name = name;
    }
    const signingInput = `${base64url(JSON.stringify(header))}.${base64url(JSON.stringify(payload))}`;
    const privateKey = Buffer.from(TEST_PRIVATE_PEM_BASE64, "base64").toString("utf8");
    const signature = crypto.sign("RSA-SHA256", Buffer.from(signingInput), privateKey);
    return `${signingInput}.${base64url(signature)}`;
  },
});

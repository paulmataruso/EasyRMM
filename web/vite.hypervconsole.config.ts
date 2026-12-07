import { mergeConfig } from "vite";
import base from "./vite.config";

// The console's production build served for the Hyper-V console browser tests (playwright.hypervconsole.config.ts). The
// base config's proxy sends /api to the server with the public Host and Origin, the way the TLS edge does; this one also
// forwards WebSockets, which the viewer's stream needs. The stream goes to the test's own relay (EASYRMM_DEV_API); every
// other call is answered by the specs themselves.
export default mergeConfig(base, {
  preview: {
    proxy: {
      "/api": {
        target: process.env.EASYRMM_DEV_API ?? "http://127.0.0.1:18199",
        ws: true,
        headers: { Host: process.env.EASYRMM_DEV_HOST ?? "rmm.localhost", Origin: `https://${process.env.EASYRMM_DEV_HOST ?? "rmm.localhost"}` },
      },
    },
  },
});

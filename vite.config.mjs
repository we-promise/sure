import { resolve } from "node:path";
import tailwindcss from "@tailwindcss/vite";
import { defineConfig } from "vite";

const app = resolve(import.meta.dirname, "app");
const railsFiles = ["config/locales", "config/routes.rb", "lib"].map((path) =>
  resolve(import.meta.dirname, path),
);
const base = "/__sure_vite/";
const railsPort = Number(process.env.SURE_RAILS_PORT ?? 3000);

if (!Number.isInteger(railsPort) || railsPort < 1 || railsPort > 65535) {
  throw new Error("SURE_RAILS_PORT must be a valid local port number");
}

function reloadRailsPages() {
  return {
    name: "sure:reload-rails-pages",
    configureServer(server) {
      let pendingReload;

      server.middlewares.use((request, response, next) => {
        if (request.url !== base) return next();

        response.writeHead(302, { Location: "/" }).end();
      });
      server.watcher.add(railsFiles);

      server.watcher.on("all", (event, file) => {
        if (!["add", "change", "unlink"].includes(event)) return;
        if (!/\.(erb|rb|js|mjs|yml|yaml)$/.test(file)) return;

        // Give Rails' file watcher time to invalidate views and asset digests.
        clearTimeout(pendingReload);
        pendingReload = setTimeout(() => server.ws.send({ type: "full-reload" }), 400);
      });

      server.httpServer?.once("close", () => clearTimeout(pendingReload));
    },
  };
}

export default defineConfig({
  root: app,
  base,
  appType: "custom",
  publicDir: false,
  plugins: [tailwindcss(), reloadRailsPages()],
  build: {
    outDir: resolve(import.meta.dirname, "tmp/vite-build"),
    emptyOutDir: true,
    rollupOptions: {
      input: resolve(app, "assets/tailwind/application.css"),
    },
  },
  resolve: {
    alias: [
      {
        find: /^\.\/(geist(?:_mono)?\/.*)$/,
        replacement: `${resolve(app, "assets/fonts").replaceAll("\\", "/")}/$1`,
      },
    ],
  },
  server: {
    host: "127.0.0.1",
    strictPort: true,
    fs: {
      allow: [resolve(app, "assets/tailwind"), resolve(app, "assets/fonts")],
    },
    proxy: {
      "^/(?!__sure_vite(?:/|$))": {
        target: `http://127.0.0.1:${railsPort}`,
        headers: { "X-Sure-Vite": "1" },
        ws: true,
      },
    },
  },
});

import { defineConfig } from "vite";
import { fileURLToPath } from "node:url";

export default defineConfig({
  root: "web",
  base: "./",
  build: {
    outDir: "../dist/web",
    emptyOutDir: true,
    rollupOptions: {
      input: {
        main: fileURLToPath(new URL("./web/index.html", import.meta.url)),
        about: fileURLToPath(new URL("./web/about/index.html", import.meta.url))
      }
    }
  },
  worker: { format: "es" },
  optimizeDeps: { exclude: ["@huggingface/transformers"] }
});

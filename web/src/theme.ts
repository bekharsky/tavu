type Theme = "light" | "dark";
const button = document.querySelector<HTMLButtonElement>("#theme-toggle")!;
const system = matchMedia("(prefers-color-scheme: dark)");
let saved: Theme | undefined;
try {
  const value = localStorage.getItem("tavu.theme");
  if (value === "light" || value === "dark") saved = value;
} catch { /* Storage may be unavailable. */ }
function apply(theme: Theme) {
  document.documentElement.dataset.theme = theme;
  const label = `Switch to ${theme === "light" ? "dark" : "light"} theme`;
  button.setAttribute("aria-label", label);
  button.title = label;
  document.querySelectorAll<HTMLIFrameElement>("#reader iframe").forEach(frame => {
    const root = frame.contentDocument?.documentElement;
    if (root) root.dataset.tavuTheme = theme;
  });
}
apply(saved ?? (system.matches ? "dark" : "light"));
button.addEventListener("click", () => {
  saved = document.documentElement.dataset.theme === "dark" ? "light" : "dark";
  try { localStorage.setItem("tavu.theme", saved); } catch { /* Keep in memory. */ }
  apply(saved);
});
system.addEventListener("change", () => { if (!saved) apply(system.matches ? "dark" : "light"); });

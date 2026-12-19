import aboutMarkup from "../about/index.html?raw";

const home = new URL("./", location.href);
const about = new URL("./about/", home);
// Keep the icon URL stable when history changes the document URL.
const icon = document.querySelector<HTMLLinkElement>('link[rel="icon"]');
if (icon) icon.href = icon.href;
const creator = document.querySelector<HTMLElement>("main")!;
const aboutLink = document.querySelector<HTMLAnchorElement>("footer a")!;
let page: HTMLElement | undefined;

function showAbout(show: boolean) {
  if (show) {
    if (!page) {
      const parsed = new DOMParser().parseFromString(aboutMarkup, "text/html");
      page = document.importNode(parsed.querySelector("main")!, true);
      page.querySelector(".back-link")?.addEventListener("click", event => {
        if (!plainClick(event)) return;
        event.preventDefault();
        navigate(home);
      });
      creator.after(page);
    }
    creator.hidden = true;
    page.hidden = false;
    document.title = "About Tavu";
  } else {
    if (page) page.hidden = true;
    creator.hidden = false;
    document.title = "Tavu — Parallel Book Creator";
    requestAnimationFrame(() => window.dispatchEvent(new Event("resize")));
  }
  window.scrollTo(0, 0);
}
function plainClick(event: Event) {
  const e = event as MouseEvent;
  return e.button === 0 && !e.metaKey && !e.ctrlKey && !e.shiftKey && !e.altKey;
}
function navigate(url: URL) {
  history.pushState(null, "", url);
  showAbout(url.pathname === about.pathname);
}
aboutLink.addEventListener("click", event => {
  if (!plainClick(event)) return;
  event.preventDefault();
  navigate(about);
});
document.querySelector(".brand")?.addEventListener("click", event => {
  if (location.pathname !== about.pathname || !plainClick(event)) return;
  event.preventDefault();
  navigate(home);
});
window.addEventListener("popstate", () => showAbout(location.pathname === about.pathname));

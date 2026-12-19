// Keep both ends of a filename visible, including its extension.
export function fitFileName(element: HTMLElement, name: string) {
  element.textContent = name;
  element.title = name;
  if (!name || element.scrollHeight <= element.clientHeight + 1) return;

  const graphemes = typeof Intl.Segmenter === "function"
    ? Array.from(new Intl.Segmenter(undefined, { granularity: "grapheme" }).segment(name), part => part.segment)
    : Array.from(name);
  const shortened = (keep: number) => {
    const tail = Math.max(0, Math.round(keep * .4));
    return graphemes.slice(0, keep - tail).join("") + "…" +
      (tail ? graphemes.slice(-tail).join("") : "");
  };
  let low = 0, high = graphemes.length - 1;
  while (low < high) {
    const mid = Math.ceil((low + high) / 2);
    element.textContent = shortened(mid);
    if (element.scrollHeight <= element.clientHeight + 1) low = mid;
    else high = mid - 1;
  }
  element.textContent = shortened(low);
}

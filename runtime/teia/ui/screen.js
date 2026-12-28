// What changes on a small screen or with a finger. The widths are those of app.css.
export const isNarrow = () => matchMedia("(max-width: 800px)").matches; // the sidebar lies over the conversation
export const isPhone = () => matchMedia("(max-width: 660px)").matches; // a panel takes the whole screen
export const isTouch = () => matchMedia("(pointer: coarse)").matches;

// The keyboard of an iPhone covers the page instead of shrinking it, as index.html asks others to do: the page
// then takes the height that is left, so what is at its end stays in sight.
export function fitKeyboard() {
  const v = window.visualViewport;
  if (!v || !isTouch()) return;
  const fit = () => {
    const covered = v.scale < 1.05 && innerHeight - v.height > 80;
    document.body.style.height = covered ? v.height + "px" : "";
    if (covered) scrollTo(0, 0);
  };
  v.addEventListener("resize", fit);
  v.addEventListener("scroll", fit);
}

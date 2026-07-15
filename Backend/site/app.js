(() => {
  const year = String(new Date().getFullYear());
  document.querySelectorAll("[data-current-year]").forEach((element) => {
    element.textContent = year;
  });

  if (window.location.hostname !== "share.5q.io") return;

  const match = window.location.pathname.match(
    /^\/(profiles?|reels?)\/([0-9a-f-]+)\/?$/i,
  );
  if (!match) return;

  const action = document.querySelector("#hero-action");
  const label = action?.querySelector("span");
  const note = document.querySelector("#device-note");
  if (!(action instanceof HTMLAnchorElement) || label === null) return;

  action.href = `fiveq://${match[1]}/${match[2]}`;
  label.textContent = "Open in 5Q";
  if (note !== null) {
    note.lastChild.textContent = " Opens the installed iPhone app";
  }
})();

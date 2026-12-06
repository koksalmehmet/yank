const REPO_API = "https://api.github.com/repos/koksalmehmet/yank";
const THOUSAND = 1000;
const TOAST_MS = 1400;
const MENU_CLOSE_MS = 140;

const primary = document.querySelector(".primary");
const disclosure = document.querySelector(".platforms");
const toggle = disclosure.querySelector(".more");
const menu = disclosure.querySelector(".menu");
const menuList = menu.querySelector("ul");
const footer = document.querySelector(".bottom");
const options = [...menu.querySelectorAll("a")];

disclosure.classList.add("enhanced");

function detectPlatform() {
  const ua = navigator.userAgent;
  if (/iPhone|iPad|iPod/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1)) return "ios";
  if (/Android/.test(ua)) return "android";
  if (/Windows/.test(ua)) return "windows";
  if (/Macintosh/.test(ua)) return "mac";
  if (/CrOS/.test(ua)) return "web";
  if (/Linux/.test(ua)) return "linux";
  return "web";
}

const mine = options.find((option) => option.dataset.os === detectPlatform()) ?? options[0];
primary.href = mine.href;
primary.querySelector("svg").replaceWith(mine.querySelector("svg").cloneNode(true));
primary.querySelector(".cta").textContent = mine.dataset.cta;
document.querySelector(".under").textContent = mine.querySelector(".req").textContent;
mine.parentElement.hidden = true;
const shown = options.filter((option) => option !== mine);

function highlight(option) {
  for (const each of options) each.classList.toggle("on", each === option);
  menuList.style.setProperty("--o", option ? "1" : "0");
  if (!option) return;
  menuList.style.setProperty("--y", `${option.parentElement.offsetTop}px`);
  menuList.style.setProperty("--h", `${option.offsetHeight}px`);
}

function positionMenu() {
  menu.style.removeProperty("--menu-space");
  const gap = parseFloat(getComputedStyle(menu).getPropertyValue("--s2"));
  const button = toggle.getBoundingClientRect();
  const footerTop = footer.getBoundingClientRect().top;
  const below = Math.min(window.innerHeight, footerTop) - button.bottom - gap;
  const above = button.top - gap;
  const opensAbove = menu.offsetHeight > below && above > below;
  menu.classList.toggle("above", opensAbove);
  menu.style.setProperty("--menu-space", `${opensAbove ? above : below}px`);
}

let closeTimer = 0;
let openFrame = 0;
let closing = false;

function openMenu(focusFirst) {
  window.clearTimeout(closeTimer);
  window.cancelAnimationFrame(openFrame);
  closeTimer = 0;
  closing = false;
  disclosure.open = true;
  menu.inert = false;
  positionMenu();
  openFrame = requestAnimationFrame(() => {
    openFrame = 0;
    menu.classList.add("open");
    menuList.classList.add("ready");
  });
  if (focusFirst && shown[0]) shown[0].focus();
}

function closeMenu(returnFocus) {
  if (!disclosure.open || closing) return;
  closing = true;
  window.cancelAnimationFrame(openFrame);
  openFrame = 0;
  window.clearTimeout(closeTimer);
  menu.inert = true;
  menu.classList.remove("open");
  highlight(null);
  closeTimer = window.setTimeout(() => {
    closeTimer = 0;
    closing = false;
    disclosure.open = false;
    menuList.classList.remove("ready");
  }, MENU_CLOSE_MS);
  if (returnFocus) toggle.focus();
}

window.addEventListener("resize", () => {
  if (disclosure.open && !closing) positionMenu();
});

toggle.addEventListener("click", (event) => {
  event.preventDefault();
  if (disclosure.open && !closing) closeMenu(false);
  else openMenu(event.detail === 0);
});
toggle.addEventListener("keydown", (event) => {
  if (event.key !== "ArrowDown") return;
  event.preventDefault();
  openMenu(true);
});
menuList.addEventListener("pointerover", (event) => highlight(event.target.closest("a")));
menuList.addEventListener("pointerleave", () => highlight(menu.contains(document.activeElement) ? document.activeElement : null));
menu.addEventListener("focusin", (event) => highlight(event.target.closest("a")));
menu.addEventListener("focusout", (event) => {
  if (!menu.contains(event.relatedTarget)) highlight(null);
});
document.addEventListener("keydown", (event) => {
  if (event.key !== "Escape" || !disclosure.open || closing) return;
  event.preventDefault();
  closeMenu(true);
});
menu.addEventListener("keydown", (event) => {
  const index = shown.indexOf(document.activeElement);
  const moves = { ArrowDown: index + 1, ArrowUp: index - 1, Home: 0, End: shown.length - 1 };
  if (!(event.key in moves)) return;
  event.preventDefault();
  shown[Math.min(Math.max(moves[event.key], 0), shown.length - 1)].focus();
});
document.addEventListener("pointerdown", (event) => {
  if (!event.target.closest(".get")) closeMenu(false);
});
document.addEventListener("focusin", (event) => {
  if (!event.target.closest(".get")) closeMenu(false);
});

const toast = document.querySelector(".toast");
let toastTimer = 0;
document.addEventListener("copy", () => {
  if (!String(window.getSelection()).trim()) return;
  toast.innerHTML = 'Yanked<span class="dot">.</span>';
  toast.classList.add("show");
  window.clearTimeout(toastTimer);
  toastTimer = window.setTimeout(() => toast.classList.remove("show"), TOAST_MS);
});

function shortCount(count) {
  if (count < THOUSAND) return String(count);
  return `${(count / THOUSAND).toFixed(1).replace(/\.0$/, "")}k`;
}

async function showStars() {
  const stars = document.querySelector(".stars");
  try {
    const response = await fetch(REPO_API, { headers: { Accept: "application/vnd.github+json" } });
    if (!response.ok) throw new Error(`GitHub answered ${response.status}`);
    const { stargazers_count: count } = await response.json();
    if (!Number.isSafeInteger(count) || count < 0) throw new Error("GitHub sent no star count");
    stars.querySelector(".count").textContent = shortCount(count);
    stars.parentElement.setAttribute("aria-label", `GitHub, ${count} stars`);
    stars.hidden = false;
  } catch (error) {
    console.warn("Star count unavailable", error);
  }
}

showStars();

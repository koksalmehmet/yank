const REPO_API = "https://api.github.com/repos/koksalmehmet/yank";
const THOUSAND = 1000;
const TOAST_MS = 1400;
const MENU_CLOSE_MS = 140;

const primary = document.querySelector(".primary");
const toggle = document.querySelector(".more");
const menu = document.querySelector(".menu");
const menuList = menu.querySelector("ul");
const footer = document.querySelector(".bottom");
const options = [...menu.querySelectorAll("a")];

function detectPlatform() {
  const ua = navigator.userAgent;
  if (/iPhone|iPad|iPod/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1)) return "ios";
  if (/Android/.test(ua)) return "android";
  if (/Windows/.test(ua)) return "windows";
  if (/Macintosh/.test(ua)) return "mac";
  if (/Linux|CrOS/.test(ua)) return "linux";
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
function openMenu(focusFirst) {
  window.clearTimeout(closeTimer);
  menu.hidden = false;
  menu.inert = false;
  positionMenu();
  toggle.setAttribute("aria-expanded", "true");
  requestAnimationFrame(() => {
    menu.classList.add("open");
    menuList.classList.add("ready");
  });
  if (focusFirst) shown[0].focus();
}

function closeMenu(returnFocus) {
  if (toggle.getAttribute("aria-expanded") !== "true") return;
  window.clearTimeout(closeTimer);
  menu.inert = true;
  menu.classList.remove("open");
  toggle.setAttribute("aria-expanded", "false");
  highlight(null);
  closeTimer = window.setTimeout(() => {
    menu.hidden = true;
    menuList.classList.remove("ready");
  }, MENU_CLOSE_MS);
  if (returnFocus) toggle.focus();
}

window.addEventListener("resize", () => {
  if (toggle.getAttribute("aria-expanded") === "true") positionMenu();
});

toggle.addEventListener("click", (event) => {
  if (toggle.getAttribute("aria-expanded") === "true") closeMenu(false);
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
  if (event.key !== "Escape" || toggle.getAttribute("aria-expanded") !== "true") return;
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

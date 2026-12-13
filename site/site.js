const MENU_CLOSE_MS = 140;

const disclosure = document.querySelector(".platforms");
const toggle = disclosure.querySelector(".more");
const menu = disclosure.querySelector(".menu");
const menuList = menu.querySelector("ul");
const options = [...menu.querySelectorAll("a")];

disclosure.classList.add("enhanced");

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
  const below = window.innerHeight - button.bottom - gap;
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
  if (focusFirst && options[0]) options[0].focus();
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
  const index = options.indexOf(document.activeElement);
  const moves = { ArrowDown: index + 1, ArrowUp: index - 1, Home: 0, End: options.length - 1 };
  if (!(event.key in moves)) return;
  event.preventDefault();
  options[Math.min(Math.max(moves[event.key], 0), options.length - 1)].focus();
});
document.addEventListener("pointerdown", (event) => {
  if (!event.target.closest(".get")) closeMenu(false);
});
document.addEventListener("focusin", (event) => {
  if (!event.target.closest(".get")) closeMenu(false);
});

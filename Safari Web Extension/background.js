// "Download with Swirl": hands the address of a link, picture, film or page to Swirl, with the page it's on, through the
// extension's own part of the app (SafariWebExtensionHandler.swift). It never reads or sends cookies or anything else of
// the page: where a site needs a sign-in, Swirl asks for it.

const MENU = "download-with-swirl";
const KINDS = /^(https?|ftps?|sftp|magnet):/i;

function words(name) {
  return browser.i18n.getMessage(name) || "Download with Swirl";
}

// Only addresses Swirl can take, and only as much of them as any address needs.
function address(text) {
  if (typeof text !== "string") return null;
  const trimmed = text.trim();
  return trimmed.length > 0 && trimmed.length <= 8192 && KINDS.test(trimmed) && !/[\r\n\0]/.test(trimmed) ? trimmed : null;
}

function send(link, page) {
  const url = address(link);
  if (!url) return;
  const from = address(page);
  browser.runtime.sendNativeMessage("app.bitrig.swirl", { url, page: from && /^https?:/i.test(from) ? from : null }).catch(() => {});
}

// iOS has no menus for links, and Safari may start the extension again at any time, so the menu is made anew each time.
function makeMenu() {
  if (!browser.contextMenus) return;
  browser.contextMenus.removeAll().then(() => {
    browser.contextMenus.create({ id: MENU, title: words("menu_title"), contexts: ["link", "image", "video", "audio", "page"] });
  });
}

browser.runtime.onInstalled.addListener(makeMenu);
browser.runtime.onStartup.addListener(makeMenu);

if (browser.contextMenus) {
  browser.contextMenus.onClicked.addListener((info, tab) => {
    if (info.menuItemId !== MENU) return;
    send(info.linkUrl || info.srcUrl || info.pageUrl, (tab && tab.url) || info.pageUrl);
  });
}

// The button in the toolbar hands over the page that's open.
browser.action.onClicked.addListener((tab) => {
  if (tab) send(tab.url, null);
});

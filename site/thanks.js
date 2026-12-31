(function () {
  var href = document.documentElement.getAttribute("data-download");
  if (!href) return;
  window.setTimeout(function () {
    window.location.assign(href);
  }, 300);
})();

document.addEventListener('htmx:sseClose', (event) => {
  if (event.detail.type === 'message') {
    window.location.assign('/login?manual=1');
  }
});

(function () {
    const input = document.getElementById('search-input');
    const resultsList = document.getElementById('search-results');
    const emptyMsg = document.getElementById('search-empty');
    if (!input) return;

    const idx = elasticlunr.Index.load(window.searchIndex);

    const initial = new URLSearchParams(window.location.search).get('q') || '';
    if (initial) { input.value = initial; doSearch(initial); }

    input.addEventListener('input', () => {
        const q = input.value.trim();
        history.replaceState(null, '', q ? `?q=${encodeURIComponent(q)}` : location.pathname);
        doSearch(q);
    });

    function doSearch(q) {
        resultsList.innerHTML = '';
        emptyMsg.hidden = true;
        if (!q) return;
        const hits = idx.search(q, { expand: true, fields: { title: { boost: 2 }, body: { boost: 1 } } });
        if (!hits.length) { emptyMsg.hidden = false; return; }
        hits.slice(0, 10).forEach(({ ref }) => {
            const doc = idx.documentStore.getDoc(ref);
            const li = document.createElement('li');
            li.innerHTML = `<a href="${ref}">${doc.title}</a>`;
            resultsList.appendChild(li);
        });
    }
})();

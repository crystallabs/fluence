var Fluence = {
	editor : {},
	// The current user's preferences (Fluence::User::Settings), set by
	// the layout right after this script. Defaults for pages that lack
	// them.
	settings : {
		editor_mode: "default",
		side_by_side: false,
		fullscreen: false,
		autosave_delay: 3,
		theme: "auto"
	}
};

// Headers of the POST requests made over fetch: a JSON answer is asked
// for, and the session's CSRF token (from the layout's csrf-token meta
// tag, see Fluence::CSRF) is sent along, as forms do in a hidden field.
Fluence.postHeaders = function() {
	var meta = document.querySelector('meta[name="csrf-token"]');
	return { "Accept": "application/json", "X-CSRF-Token": meta ? meta.content : "" };
}

// The result in the answer to such a request. Errors from outside the wiki's
// own actions (a size limit, a proxy) come as something other than JSON.
Fluence.result = function(response) {
	return response.text().then(function(text) {
		try {
			return JSON.parse(text);
		} catch (error) {
			return { success: false, error: response.status + " " + response.statusText };
		}
	});
}

// Elements are looked up by tag and id: the headings of the page shown
// have ids too ("# Attachments"), and come first in the document.

// The EasyMDE instance of the page editor, once initialized.
var editor;

// Creates the page editor in edit or preview mode, then reveals the form
// (hidden until now so the mode switch happens out of sight).
//
// A draft left by an earlier visit is restored by EasyMDE; the editor then
// opens in edit mode behind a notice offering to discard it. A draft equal
// to the saved page is dropped silently, and no draft is kept until the
// content is actually changed, so the notice appears only for real edits.
//
// The form's "base" is the version of the page being edited. The server does
// not save over any other version, but shows this page again, with the text
// that was not saved and a warning. That text is then a draft like any other.
Fluence.editor.init = function(open_in_edit) {
	var form = document.getElementById("edit-page");
	var text = form.elements.body.value;
	var conflict = !document.querySelector("div#conflict-notice").hidden;
	var saved = Fluence.editor.saved = conflict ? null : text;
	editor = new EasyMDE(Fluence.mde_options(true));
	new MutationObserver(Fluence.editor.updateButtons)
		.observe(editor.toolbar_div, { attributes: true, attributeFilter: ["class"] });
	var draft = editor.options.autosave.foundSavedValue === true;
	if (draft && editor.value() === saved)
		draft = false;
	if (conflict) {
		open_in_edit = true;
		if (editor.value() !== text) editor.value(text);
	} else if (!draft)
		Fluence.editor.dropDraft();
	else {
		open_in_edit = true;
		document.getElementById("draft-notice").hidden = false;
		var base = Fluence.editor.draftBase();
		if (base && base !== form.elements.base.value) {
			form.elements.base.value = base;
			document.querySelector("span#draft-outdated").hidden = false;
		}
	}
	// EasyMDE stores the text only.
	editor.autosave = function() {
		EasyMDE.prototype.autosave.call(editor);
		Fluence.editor.draftBase(form.elements.base.value);
	};
	if (open_in_edit)
		Fluence.editor.startEditing();
	else {
		Fluence.editor.togglePreview();
		// The browser looked for the #section of the URL before the preview
		// was there (EasyMDE shows it after a timeout of 1 ms).
		if (location.hash)
			setTimeout(function() { location.replace(location.hash); }, 1);
	}
	// The save may fail (the session has expired, the server is down), so the
	// draft stays, up to date, until the page opens with the same content.
	form.addEventListener("submit", function(event) {
		if (editor.options.autosave.enabled) editor.autosave();
		// "Save and continue" is about to change the base.
		if (Fluence.editor.saving) {
			event.preventDefault();
			Fluence.editor.saving.then(function(saved) { if (saved) form.requestSubmit(event.submitter); });
		}
	});
	form.classList.remove("invisible");
}

// The version of the page which the stored draft is based on. Sets it if
// *base* is given, and removes it if that is null.
Fluence.editor.draftBase = function(base) {
	var key = "fluence_base_" + location.pathname;
	try {
		if (base === undefined) return localStorage.getItem(key);
		if (base === null) localStorage.removeItem(key);
		else localStorage.setItem(key, base);
	} catch (error) {
		// No storage, no drafts.
	}
	return null;
}

// Renders the page for view mode and the side-by-side preview. As long as
// the text is the saved one, that is the server's rendering, which readers
// get: with the anchors the table of contents links to, and with emoji.
// Changed text is rendered by EasyMDE.
Fluence.editor.render = function(text) {
	var page = document.querySelector("template#page-html");
	if (!page || text !== Fluence.editor.saved)
		return editor.markdown(text);
	Fluence.highlight(page.content);
	return page.innerHTML;
}

// Highlights the code blocks below *root*. If highlight.js does not know the
// language of one, it is left to pick a similar one, as EasyMDE does.
Fluence.highlight = function(root) {
	root.querySelectorAll("pre code:not([data-highlighted])").forEach(function(code) {
		var language = /(?:^|\s)language-(\S+)/.exec(code.className);
		if (language && !hljs.getLanguage(language[1])) code.removeAttribute("class");
		hljs.highlightElement(code);
	});
}

// Entering edit mode: applies the user's preferred layout (side-by-side
// preview, fullscreen) and focuses the editor.
Fluence.editor.startEditing = function() {
	var settings = Fluence.settings;
	if (settings.side_by_side && !editor.isSideBySideActive())
		editor.toggleSideBySide();
	if (settings.fullscreen && !editor.isFullscreenActive())
		editor.toggleFullScreen();
	editor.codemirror.focus();
}

// Removes the stored draft, including one EasyMDE is about to write, and
// the "Autosaved" note in the status bar that went with it.
Fluence.editor.dropDraft = function() {
	clearTimeout(editor._autosave_timeout);
	editor.clearAutosavedValue();
	Fluence.editor.draftBase(null);
	var note = document.querySelector(".editor-statusbar .autosave");
	if (note) note.textContent = "";
}

// "Discard draft" on the notice: forget the draft and reload the saved page.
Fluence.editor.discardDraft = function() {
	Fluence.editor.dropDraft();
	location.replace(location.pathname + "?edit");
}

// Renaming does not save the page. Unsaved changes would stay behind, as a
// draft under the old name.
Fluence.editor.confirmRename = function() {
	return editor.value() === Fluence.editor.saved ||
		confirm("The page has unsaved changes, which would be left behind under the old name. Rename it anyway?");
}

// "Save and continue": saves over fetch and keeps editing, with cursor,
// scroll position, and mode intact. The server answers JSON when asked
// for it. Returns false so the button does not submit the form (without
// JavaScript the same button submits normally and the editor reopens).
//
// Fluence.editor.saving is a promise while this is going on: another save
// has to wait for the version that the first one makes, and is dropped if
// that fails, so that nobody saves again without having seen the reason.
Fluence.editor.saveAndContinue = function(form) {
	if (Fluence.editor.saving) {
		Fluence.editor.saving.then(function(saved) { if (saved) Fluence.editor.saveAndContinue(form); });
		return false;
	}
	var base = form.elements.base;
	var conflict = document.querySelector("div#conflict-notice");
	var summary = document.querySelector("input#input-summary");
	var status = document.querySelector("span#save-status");
	var sent = { body: editor.value(), summary: summary.value };
	status.textContent = "Saving…";
	Fluence.editor.saving = fetch(form.action, {
		method: "POST",
		headers: Fluence.postHeaders(),
		body: new URLSearchParams({ "body": sent.body, "summary": sent.summary, "base": base.value, "continue": "1" })
	})
		.then(Fluence.result)
		.then(function(result) {
			if (result.base) base.value = result.base;
			conflict.hidden = !result.conflict;
			if (result.success) {
				// What was typed in the meantime is not saved yet.
				if (editor.value() === sent.body) Fluence.editor.dropDraft();
				else if (editor.options.autosave.enabled) editor.autosave();
				if (Fluence.editor.saved !== sent.body) {
					Fluence.editor.saved = sent.body;
					document.querySelectorAll("template#page-html").forEach(function(page) { page.remove(); });
				}
				if (summary.value === sent.summary) summary.value = "";
				status.textContent = "Saved " + new Date().toLocaleTimeString();
			} else if (result.conflict) {
				status.textContent = "Not saved";
				conflict.querySelector("strong").textContent = result.error;
				conflict.scrollIntoView({ block: "center" });
			} else
				status.textContent = "Not saved: " + (result.error || "unknown error");
			return result.success;
		})
		.catch(function(error) { status.textContent = "Not saved: " + error; })
		.then(function(saved) {
			Fluence.editor.saving = null;
			return saved;
		});
	return false;
}

// Elements the markdown renderer produces, with the attributes they may
// have (see Fluence.sanitize).
Fluence.allowedElements = new Map(Object.entries({
	h1: ["id"], h2: ["id"], h3: ["id"], h4: ["id"], h5: ["id"], h6: ["id"],
	p: [], br: [], hr: [], blockquote: [], pre: [], em: [], strong: [], del: [],
	ul: [], ol: ["start"], li: [], code: ["class"], span: ["class"],
	a: ["href", "title"], img: ["src", "alt", "title"],
	table: [], thead: [], tbody: [], tr: [], th: ["align"], td: ["align"],
	input: ["type", "checked", "disabled"]
}));

// Cleans the HTML the editor renders from a page. EasyMDE passes raw HTML
// in the markdown through, so without this anyone allowed to edit a page
// could run script in the browser of every user opening it. As in the
// server's rendering, raw markup is dropped and its text kept. The document
// parsed into is inert: nothing in it loads or runs.
Fluence.sanitize = function(html) {
	var body = new DOMParser().parseFromString(html, "text/html").body;
	Array.from(body.querySelectorAll("*")).forEach(function(element) {
		var name = element.localName;
		var attributes = Fluence.allowedElements.get(name);
		if (element.namespaceURI !== "http://www.w3.org/1999/xhtml" ||
			/^(script|style|template|noscript|noembed|noframes|iframe|object|embed|textarea|title|xmp|plaintext|select)$/.test(name))
			return element.remove();
		if (!attributes || (name === "input" && element.type !== "checkbox"))
			return element.replaceWith(...element.childNodes);
		Array.from(element.attributes).forEach(function(attribute) {
			if (!attributes.includes(attribute.name) ||
				(/^(href|src)$/.test(attribute.name) && !Fluence.safeUrl(attribute.value, name === "img")))
				element.removeAttribute(attribute.name);
		});
		// Only the classes of highlighted code; others could restyle the page.
		if (element.hasAttribute("class"))
			element.className = element.className.split(/\s+/).filter(function(c) { return /^(hljs|language)-|_$/.test(c); }).join(" ");
		if (name === "input") element.disabled = true;
	});
	return body.innerHTML;
}

Fluence.safeUrl = function(value, image) {
	try {
		var url = new URL(value, document.baseURI);
	} catch (error) {
		return false;
	}
	return url.origin === location.origin && url.protocol === location.protocol ||
		/^(https?|ftp|mailto|tel):$/.test(url.protocol) ||
		(image && /^data:image\/(png|gif|jpeg|webp)[;,]/i.test(url.href));
}

Fluence.mde_options = function(can_edit) {
	var delay = Fluence.settings.autosave_delay;
	var options = {
		// All assets are served locally; never let the editor pull
		// Font Awesome or spell-checker dictionaries from a CDN.
		autoDownloadFontAwesome: false,
		spellChecker: false,
		renderingConfig: { codeSyntaxHighlighting: true, sanitizerFunction: Fluence.sanitize },
		previewRender: Fluence.editor.render,
		status: ["autosave", "lines", "words", "cursor"],
		shortcuts: { drawTable: "Cmd-Alt-T", undo: "Cmd-Z", redo: "Cmd-Y" },
		// Unsaved edits are kept as a draft in the browser's localStorage,
		// keyed by page path, and restored on the next visit (see
		// Fluence.editor.init); saving the page discards the draft. The
		// delay is the user's setting; 0 turns drafts off. "binded" keeps
		// EasyMDE from removing the draft when the form is submitted, before
		// it is known whether the page was saved.
		autosave: { enabled: delay > 0, delay: delay * 1000, uniqueId: location.pathname, binded: true },
		// Side-by-side and fullscreen are independent choices here.
		sideBySideFullscreen: false,
		// Do not use placeholder because it only shows in Edit mode,
		// and it is not needed there.
		//placeholder: "Please enter Edit mode to add content",
		toolbar: [
			"fullscreen"
		]
	};
	if(can_edit) {
		options["toolbar"].push(
			{ name: "preview", action: Fluence.editor.togglePreview, className: "fa fa-eye", noDisable: true, title: "View" },
			"side-by-side",
			"|",
			"bold",
			"italic",
			"strikethrough",
			"heading-smaller",
			"heading-bigger",
			"|",
			"code",
			"quote",
			"unordered-list",
			"ordered-list",
			"|",
			"link",
			"image",
			"table",
			"horizontal-rule",
			"|",
			{ name: "clean-block", action: EasyMDE.cleanBlock, className: "fa fa-eraser fa-clean-block", title: "Clear formatting" },
			{ name: "undo", action: EasyMDE.undo, className: "fa fa-undo", title: "Undo" },
			{ name: "redo", action: EasyMDE.redo, className: "fa fa-redo", title: "Redo" }
		);
	};
	return options
}

// Whether the editor is in edit mode, as opposed to view mode. EasyMDE marks
// the toolbar at once, but the preview (see isPreviewActive) only later.
Fluence.editor.isEditing = function() {
	return !editor.toolbar_div.classList.contains("disabled-for-preview");
}

// Switches the editor between view mode (EasyMDE's preview: the rendered
// page) and edit mode.
Fluence.editor.togglePreview = function(){
	editor.togglePreview();
	if (Fluence.editor.isEditing()) Fluence.editor.startEditing();
}

// Save and the change summary only make sense while editing, so they are
// hidden in view mode. Called whenever the mode changes, which EasyMDE's
// side-by-side button and keyboard shortcuts do as well.
Fluence.editor.updateButtons = function() {
	var editing = Fluence.editor.isEditing();
	document.querySelector("button#button_toggle").textContent = editing ? "View" : "Edit";
	document.querySelector("button#button_save").hidden = !editing;
	document.querySelector("div#edit-extras").hidden = !editing;
}

// Click handler of an attachment's Delete button: deletes over fetch and
// removes the row without reloading the page. The button's form action is
// the attachment URL; the server answers JSON when asked for it.
Fluence.deleteAttachment = function(button, name) {
	if (!confirm("Really delete attachment `" + name + "`?")) return false;
	var row = button.closest("li");
	fetch(button.formAction, {
		method: "POST",
		headers: Fluence.postHeaders(),
		body: new URLSearchParams({ "delete": "Delete", "media-name": name })
	})
		.then(Fluence.result)
		.then(function(result) {
			if (result.success) {
				row.remove();
				var none = document.querySelector("div#no-attachments");
				if (none) none.hidden = document.querySelector("ul#attachments").children.length > 0;
			} else
				Fluence.markRowFailed(row, result.error);
		})
		.catch(function(error) { Fluence.markRowFailed(row, String(error)); });
	return false;
}

Fluence.markRowFailed = function(row, error) {
	row.classList.add("text-danger");
	row.title = error || "Delete failed";
}

// Submit handler of the attachment form on a page: uploads each selected
// file to /media/upload and appends the outcome to the attachment list.
Fluence.upload = function(form) {
	var input = form.querySelector('input[type="file"]');
	Array.from(input.files).forEach(function(file) {
		var data = new FormData();
		data.append("pagename", form.dataset.pagename);
		data.append("file", file, file.name);
		fetch(form.action, { method: "POST", headers: Fluence.postHeaders(), body: data })
			.then(Fluence.result)
			.then(function(result) {
				if (result.success)
					Fluence.attachmentRow(result.name, result.url);
				else
					Fluence.attachmentError(file.name, result.error);
			})
			.catch(function(error) {
				Fluence.attachmentError(file.name, String(error));
			});
	});
	input.value = "";
	return false;
}

// A successfully uploaded attachment: link plus a Delete button,
// matching the server-rendered rows in views/pages/show.slang.
// A file uploaded again takes the place of its earlier row.
Fluence.attachmentRow = function(name, url) {
	document.querySelectorAll("ul#attachments a").forEach(function(link) {
		if (link.getAttribute("href") === url) link.closest("li").remove();
	});
	var row = Fluence.appendAttachment(name, "");
	row.querySelector("a").href = url;

	var hidden = document.createElement("input");
	hidden.type = "hidden";
	hidden.name = "media-name";
	hidden.value = name;

	var button = document.createElement("button");
	button.className = "btn btn-sm btn-outline-danger py-0 ms-2";
	button.type = "submit";
	button.name = "delete";
	button.value = "Delete";
	button.formAction = url;
	button.textContent = "Delete";
	button.onclick = function() {
		return Fluence.deleteAttachment(button, name);
	};

	row.appendChild(hidden);
	row.appendChild(button);
}

Fluence.attachmentError = function(name, error) {
	var row = Fluence.appendAttachment(name, "text-danger");
	var note = document.createElement("span");
	note.className = "small ms-2";
	note.textContent = "FAILED";
	row.appendChild(note);
	row.title = error || "Upload failed";
}

// Appends a row to the attachment list (hiding the "None." note) and
// returns it; the caller adds the delete button or the failure note.
Fluence.appendAttachment = function(name, extraClass) {
	var row = document.createElement("li");
	row.className = "d-flex align-items-center mb-1" + (extraClass ? " " + extraClass : "");

	var link = document.createElement("a");
	link.className = "me-auto text-break";
	link.textContent = name;
	row.appendChild(link);

	var none = document.querySelector("div#no-attachments");
	if (none) none.hidden = true;
	document.querySelector("ul#attachments").appendChild(row);
	return row;
}

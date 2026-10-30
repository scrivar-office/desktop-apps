#!/bin/bash
# Scrivar Office rebrand — AI custom rules + reference documents (v1.0.15).
# Patches the bundled ONLYOFFICE AI plugin (onlyoffice.github.io checkout, a
# SIBLING of desktop-apps — sdkjs-plugins/content/ai, v3.2.3) so every Scrivar
# AI request carries the request context the server builds the system prompt
# from: body field `scrivar: { action, documentRules, referenceIds, toolContract }`.
# The plugin still talks ONLY to the launcher's loopback proxy
# (http://127.0.0.1:41317) — no Scrivar API URL or credential in the fork.
#
# New code lives in NEW files committed directly to the fork:
#   scripts/scrivar/docProps.js  — document rules stored in the file
#                                  (custom properties ScrivarAI.1..N + ScrivarAI.count)
#   scripts/scrivar/context.js   — AI.Scrivar: setAction/getContext/attachDocLayer,
#                                  loadDocLayer/saveDocLayer, api(), subscribe routing
# This sweep only wires them into the UPSTREAM files:
#   1. index.html   — load the two scripts (the only page that loads engine.js;
#                     every request is made from the background plugin page)
#   2. engine.js    — remember each request's ActionType; take its action tag
#                     synchronously at the top of _wrapRequest (per-request,
#                     before the Block await); build + attach the context to
#                     Scrivar AI chat bodies; surface a late stream error frame
#                     that shares a batch with content chunks; route the default
#                     error toast to the Subscribe flow
#   3. register.js  — read the document's rules BEFORE a user action's Block
#                     (prefetchDocLayer; the editor skips plugin commands during
#                     Block), then tag every action (menu actions, chat) with its
#                     Scrivar id; chat's tool contract rides as
#                     context.toolContract; "Explain text in hyperlink" understands NO_LINK
#   3b. code.js     — read the open document's rules once at plugin init
#   4. annotators   — spelling/grammar/custom assistants tag their requests
#                     (they never read the document: cache only)
#   5. helperFuncs  — "OnlyOffice" -> "Scrivar Office" in the AI tool prompts
#   6. library.js   — Asc.Editor.callCommand goes through the shared one-at-a-time
#                     command queue (ScrivarDocProps.runCommand); clearer
#                     Make shorter / Keywords / Explain-as-link prompts
#   7. (marker SCRIVAR-TABS) the docked AI panel with Chat / Rules / References tabs:
#      register.js  — the chatbot opens docked (panelRight) unless the user undocked
#                     it; the background page answers the tabs' document requests
#                     (AI.Scrivar.attachPanel, context.js)
#      chat.html    — tab strip + the two tab panels; loads scripts/scrivar/
#                     {docProps,context,panelModel,panel,rulesTab,referencesTab}.js
#                     and resources/styles/scrivar-tabs.css (new files, committed
#                     directly to the fork)
#
# Run order: AFTER patch-ai-plugin.sh (several anchors include its
# SCRIVAR-NOTICE / SCRIVAR-LOCK edits). Re-run after any onlyoffice.github.io
# upstream rebase. Idempotent: every edit is guarded by its marker (SCRIVAR-RULES,
# or SCRIVAR-TABS for section 7) in its file, and every anchor is asserted
# (fails loudly when upstream moved).
set -euo pipefail
cd "$(dirname "$0")/../../onlyoffice.github.io/sdkjs-plugins/content/ai"

for f in scripts/scrivar/docProps.js scripts/scrivar/context.js scripts/scrivar/panelModel.js \
         scripts/scrivar/panel.js scripts/scrivar/rulesTab.js scripts/scrivar/referencesTab.js \
         resources/styles/scrivar-tabs.css; do
    [ -f "$f" ] || { echo "ERROR: $f missing (commit the Scrivar plugin files first)"; exit 1; }
done

python3 - <<'PY'
MARKER = 'SCRIVAR-RULES'

def patch(path, pairs, counts=None, marker=MARKER):
    """Apply (old, new) replacements once each; marker-guarded per file."""
    s = open(path).read()
    if marker in s:
        print(path + ': ' + marker + ' already applied')
        return
    for old, new in pairs:
        n = s.count(old)
        if n != 1:
            raise SystemExit('ERROR: %s anchor found %d times (want 1): %r' % (path, n, old[:80]))
        s = s.replace(old, new, 1)
    if marker not in s:
        raise SystemExit('ERROR: %s patched without the %s marker' % (path, marker))
    open(path, 'w').write(s)
    print(path + ': ' + marker + ' applied')

# --- 1. index.html: load docProps.js + context.js right after the engine -----
patch('index.html', [
("""  <script type="text/javascript" src="scripts/engine/engine.js"></script>
""",
"""  <script type="text/javascript" src="scripts/engine/engine.js"></script>
  <!-- SCRIVAR-RULES: Scrivar AI request context + document rules storage -->
  <script type="text/javascript" src="scripts/scrivar/docProps.js"></script>
  <script type="text/javascript" src="scripts/scrivar/context.js"></script>
"""),
])

# --- 2. engine.js -------------------------------------------------------------
CTX_DOC = """		// SCRIVAR-RULES: the Scrivar AI request context (action, document rules,
		// references, tool contract). The action is this request's own tag, taken
		// in _wrapRequest; the document rules come from AI.Scrivar's cache.
		let scrivarCtx = (window.AI && AI.Scrivar) ? AI.Scrivar.getContext(this.actionType, this.scrivarAction || null) : null;
		if (scrivarCtx && !AI.Scrivar.isScrivarProvider(provider))
			scrivarCtx = null;
		if (scrivarCtx)
			await AI.Scrivar.attachDocLayer(scrivarCtx);
"""
LATE5 = """
					// SCRIVAR-RULES: a late error frame (stream failed after some text)
					// can share a batch with content chunks — look past chunks[0].
					if (!errorObj && window.AI && AI.Scrivar)
						errorObj = AI.Scrivar.findStreamError(chunks);"""
LATE4 = """
				// SCRIVAR-RULES: a late error frame (stream failed after some text)
				// can share a batch with content chunks — look past chunks[0].
				if (!errorObj && window.AI && AI.Scrivar)
					errorObj = AI.Scrivar.findStreamError(chunks);"""
patch('scripts/engine/engine.js', [
# a. every request remembers its ActionType (TextAnalyze etc.)
("""		return new AI.Request(model);
	};
""",
"""		let request = new AI.Request(model);
		request.actionType = action; // SCRIVAR-RULES: getContext() falls back on it
		return request;
	};
"""),
# a2. the action tag belongs to THIS request: take it synchronously, before
#     _wrapRequest's first await (StartAction Block), so a background request
#     tagging itself during that await cannot steal or overwrite it.
("""	AI.Request.prototype._wrapRequest = async function(func, data, block, streamFunc) {
""",
"""	AI.Request.prototype._wrapRequest = async function(func, data, block, streamFunc) {
		this.scrivarAction = (window.AI && AI.Scrivar) ? AI.Scrivar.takeAction() : null; // SCRIVAR-RULES
"""),
# b. one subscribe flow: the default error toast (right-click actions,
#    annotators) opens the Cloud & AI window when the add-on is not active.
("""						setTimeout(async function(){
							await Asc.Library.SendError(err.message, 0);
						}, 100);""",
"""						setTimeout(async function(){
							// SCRIVAR-RULES: not subscribed -> the chat banner's Subscribe
							// action (launcher Cloud & AI window), not a warning toast.
							// block = a right-click action; otherwise a background check.
							if (window.AI && AI.Scrivar && await AI.Scrivar.routeErrorToSubscribe(err, { interactive : !!block }))
								return;
							await Asc.Library.SendError(err.message, 0);
						}, 100);"""),
# c. _chatRequest: build the context
("""		let headers = AI._getHeaders(provider);

		let isMessages = Array.isArray(content);
""",
"""		let headers = AI._getHeaders(provider);

""" + CTX_DOC + """
		let isMessages = Array.isArray(content);
"""),
("""				objRequest.body = provider.getChatCompletions(requestBody, this.model);
""",
"""				objRequest.body = provider.getChatCompletions(requestBody, this.model);
				if (scrivarCtx) objRequest.body.scrivar = scrivarCtx; // SCRIVAR-RULES
"""),
("""					objRequest.body = provider.getChatCompletions({ messages : [{role:"user",content:message}] }, model);
""",
"""					objRequest.body = provider.getChatCompletions({ messages : [{role:"user",content:message}] }, model);
					if (scrivarCtx) objRequest.body.scrivar = scrivarCtx; // SCRIVAR-RULES
"""),
("""

					if (errorObj) {
						throw {""",
LATE5 + """

					if (errorObj) {
						throw {"""),
# d. _chatRequestAgent: build the context
("""		let headers = AI._getHeaders(provider);

		let objRequest = {
			headers : headers,
			method : "POST"
		};

		let isStreaming = (undefined !== streamFunc);
		let options = { streaming: isStreaming };
""",
"""		let headers = AI._getHeaders(provider);

""" + CTX_DOC + """
		let objRequest = {
			headers : headers,
			method : "POST"
		};

		let isStreaming = (undefined !== streamFunc);
		let options = { streaming: isStreaming };
"""),
("""		objRequest.body = provider.getChatCompletions({ messages : content.messages }, this.model);
""",
"""		objRequest.body = provider.getChatCompletions({ messages : content.messages }, this.model);
		if (scrivarCtx) objRequest.body.scrivar = scrivarCtx; // SCRIVAR-RULES
"""),
("""

				if (errorObj) {
					throw {""",
LATE4 + """

				if (errorObj) {
					throw {"""),
])

# --- 3. register.js -------------------------------------------------------------
import re
p = 'scripts/engine/register.js'
s = open(p).read()
if MARKER in s:
    print(p + ': ' + MARKER + ' already applied')
else:
    # a. menu actions: tag right after the prompt is built (the request follows)
    PROMPT_ACTIONS = [
        ('getSummarizationPrompt', 'summarize'),
        ('getTextRewritePrompt', 'rewrite'),
        ('getTextLongerPrompt', 'longer'),
        ('getTextShorterPrompt', 'shorter'),
        ('getExplainPrompt', 'explain'),
        ('getExplainAsLinkPrompt', 'explain_link'),
        ('getFixAndSpellPrompt', 'fix'),
        ('getTextKeywordsPrompt', 'keywords'),
        ('getTranslatePrompt', 'translate'),
    ]
    for fn, action in PROMPT_ACTIONS:
        rx = re.compile(r'^([ \t]*)(let prompt = Asc\.Prompts\.' + fn + r'\([^\n]*\);\n)', re.M)
        n = len(rx.findall(s))
        if n < 1:
            raise SystemExit('ERROR: register.js anchor not found: let prompt = Asc.Prompts.%s(...)' % fn)
        # read this document's rules BEFORE the request's Block starts (the
        # editor skips plugin commands during Block), then tag the request on
        # the line right before it.
        s = rx.sub(lambda m: m.group(1) + "if (AI.Scrivar) await AI.Scrivar.prefetchDocLayer(); // SCRIVAR-RULES\n" +
                   m.group(1) + m.group(2) + m.group(1) +
                   "AI.Scrivar && AI.Scrivar.setAction('" + action + "'); // SCRIVAR-RULES\n", s)
        print('register.js: %s -> %s (%d site%s)' % (fn, action, n, '' if n == 1 else 's'))

    pairs = [
    # b0. chat: read the document's rules before the first turn's Block
    ("""				iteration++;

				await Asc.Editor.callMethod("StartAction", ["Block", "AI (" + requestEngine.modelUI.name + ")"]);""",
     """				iteration++;

				// SCRIVAR-RULES: read this document's rules BEFORE the Block (the
				// editor skips plugin commands during a Block long action).
				if (AI.Scrivar && iteration === 1)
					await AI.Scrivar.prefetchDocLayer();

				await Asc.Editor.callMethod("StartAction", ["Block", "AI (" + requestEngine.modelUI.name + ")"]);"""),
    # b. chat: tag every agent-loop turn right before the request (sync)
    ("""				let isStreamToChat = false;
				let fullResponse = await requestEngine.chatRequestAgent(""",
     """				let isStreamToChat = false;
				AI.Scrivar && AI.Scrivar.setAction('chat'); // SCRIVAR-RULES
				let fullResponse = await requestEngine.chatRequestAgent("""),
    # c. chat: the function-calling contract rides as context.toolContract
    ("""				if ("" === AgentState.systemToolsPrompt)
					AgentState.systemToolsPrompt = window.EditorHelper.getSystemPrompt();

				if (requestData.messages.length === 0 || requestData.messages[0].role !== "system") {""",
     """				if ("" === AgentState.systemToolsPrompt)
					AgentState.systemToolsPrompt = window.EditorHelper.getSystemPrompt();

				// SCRIVAR-RULES: for Scrivar AI the function-calling contract rides as
				// context.toolContract (the server puts it in the one system prompt),
				// so it is not sent a second time as a system message.
				if (AI.Scrivar && AI.Scrivar.adoptToolContract(provider, AgentState.systemToolsPrompt)) {
					// sent as context.toolContract
				} else if (requestData.messages.length === 0 || requestData.messages[0].role !== "system") {"""),
    # d. "Explain text in hyperlink": NO_LINK (or no URL at all) = no link found
    ("""			result = result.replace(/\\n\\n/g, '\\n');
			await Asc.Library.InsertAsHyperlink(result);""",
     """			// SCRIVAR-RULES: the prompt answers NO_LINK when no reliable page exists.
			if (result.indexOf('NO_LINK') !== -1 || result.indexOf('http') === -1) {
				await Asc.Library.SendError(Asc.plugin.tr('No reference link was found for this text.'), 0);
				return;
			}

			result = result.replace(/\\n\\n/g, '\\n');
			await Asc.Library.InsertAsHyperlink(result);"""),
    ]
    for old, new in pairs:
        n = s.count(old)
        if n != 1:
            raise SystemExit('ERROR: register.js anchor found %d times (want 1): %r' % (n, old[:80]))
        s = s.replace(old, new, 1)
    open(p, 'w').write(s)
    print(p + ': ' + MARKER + ' applied')

# --- 3b. code.js: read the open document's rules at plugin init -------------
patch('scripts/code.js', [
("""		Asc.Buttons.registerContextMenu();
		Asc.Buttons.registerToolbarMenu();
""",
"""		Asc.Buttons.registerContextMenu();
		Asc.Buttons.registerToolbarMenu();
		if (window.AI && AI.Scrivar) AI.Scrivar.prefetchDocLayer(); // SCRIVAR-RULES: this document's rules, read at open
"""),
])

# --- 4. annotators: tag right before each request (sync with the engine) ----
patch('scripts/text-annotations/spelling.js', [
("""	let response = await this.chatRequest(argPrompt);
""",
"""	AI.Scrivar && AI.Scrivar.setAction('annotate_spelling'); // SCRIVAR-RULES
	let response = await this.chatRequest(argPrompt);
"""),
])
patch('scripts/text-annotations/grammar.js', [
("""	let response = await this.chatRequest(argPrompt);
""",
"""	AI.Scrivar && AI.Scrivar.setAction('annotate_grammar'); // SCRIVAR-RULES
	let response = await this.chatRequest(argPrompt);
"""),
])
# custom assistants (assistant-replace / -hint / -replace-hint) all request here
patch('scripts/text-annotations/custom-annotations/custom-annotator.js', [
("""        let response = await this.chatRequest(argPrompt);
""",
"""        AI.Scrivar && AI.Scrivar.setAction('assistant'); // SCRIVAR-RULES
        let response = await this.chatRequest(argPrompt);
"""),
])

# --- 5. helperFuncs.js: rebrand the AI tool prompts ---------------------------
p = 'scripts/helpers/helperFuncs.js'
s = open(p).read()
if MARKER in s:
    print(p + ': ' + MARKER + ' already applied')
else:
    n = s.count('OnlyOffice')
    if n < 1:
        raise SystemExit('ERROR: helperFuncs.js has no "OnlyOffice" to rebrand')
    anchor = 'EditorHelperImpl.prototype.getToolsSystemPrompt = function() {\n'
    if s.count(anchor) != 1:
        raise SystemExit('ERROR: helperFuncs.js getToolsSystemPrompt anchor not found')
    s = s.replace('OnlyOffice', 'Scrivar Office')
    s = s.replace(anchor,
        '// SCRIVAR-RULES: the AI tool prompts name the editor "Scrivar Office". The\n'
        '// getSystemPrompt() contract is sent as context.toolContract for Scrivar AI\n'
        '// (register.js / AI.Scrivar.adoptToolContract).\n' + anchor, 1)
    open(p, 'w').write(s)
    print(p + ': ' + MARKER + ' applied (%d "OnlyOffice" rebranded)' % n)

# --- 6. library.js: prompt templates -------------------------------------------
patch('scripts/engine/library.js', [
# one command at a time: the plugin API has a single callCommand callback slot
("""	Editor.callCommand = async function(func)
	{
		return new Promise(resolve => (function(){""",
"""	Editor.callCommand = async function(func)
	{
		// SCRIVAR-RULES: one command at a time through the queue shared with the
		// Scrivar document-rules reads (the plugin API has ONE callCommand
		// callback slot; overlapping commands swap or lose their results).
		if (window.ScrivarDocProps && window.ScrivarDocProps.runCommand)
			return await window.ScrivarDocProps.runCommand(func);
		return new Promise(resolve => (function(){"""),
("""		getTextShorterPrompt(content) {
			let prompt = "Make the following text simpler. Return only the resulting text.";
			prompt += "Text: \\"\\"\\"\\n";""",
"""		getTextShorterPrompt(content) {
			// SCRIVAR-RULES: "shorter" (upstream asked for "simpler").
			let prompt = "Make the following text shorter while keeping its meaning. Return only the resulting text.";
			prompt += "\\nText: \\"\\"\\"\\n";"""),
("""		getTextKeywordsPrompt(content) {
			let prompt = `Get Key words from this text: "${content}"`;
			return prompt;
		},""",
"""		getTextKeywordsPrompt(content) {
			// SCRIVAR-RULES: one plain line (upstream's answer came back as markdown lists).
			let prompt = "List the key words and phrases from this text as a single comma-separated line of plain text, with no heading, numbering or formatting.";
			prompt += "\\nText: \\"\\"\\"\\n";
			prompt += content;
			prompt += "\\n\\"\\"\\"";
			return prompt;
		},"""),
("""		getExplainAsLinkPrompt(content) {
			let prompt = "Give a link to the explanation of the following text. Return only the resulting link.";
			prompt += "Text: \\"\\"\\"\\n";""",
"""		getExplainAsLinkPrompt(content) {
			// SCRIVAR-RULES: no invented URLs; register.js treats NO_LINK as "no link found".
			let prompt = "Give one link to a well-known reference page (such as Wikipedia) that explains the following text. Return only the URL. If you are not certain such a page exists, return exactly: NO_LINK";
			prompt += "\\nText: \\"\\"\\"\\n";"""),
])
# --- 7. SCRIVAR-TABS: docked AI panel with Chat / Rules / References tabs ------
TABS = 'SCRIVAR-TABS'

# register.js: open docked by default (a user's explicit undock choice, stored
# by onDockedChanged, is kept); hand the chat window to the background-page
# host for the tabs' document reads/writes (AI.Scrivar.attachPanel).
patch('scripts/engine/register.js', [
("""		let panelPlace = window.localStorage.getItem("onlyoffice_ai_chat_placement") || "window";
""",
"""		// SCRIVAR-TABS: the AI panel opens docked on the right unless the user undocked it
		let panelPlace = window.localStorage.getItem("onlyoffice_ai_chat_placement") || "panelRight";
"""),
("""		chatWindow.attachEvent("onStopAgent", function() {
""",
"""		// SCRIVAR-TABS: the Rules / References tabs ask THIS page for every document
		// read/write (the shared command queue); see AI.Scrivar.attachPanel
		if (window.AI && AI.Scrivar && AI.Scrivar.attachPanel) AI.Scrivar.attachPanel(chatWindow);
		chatWindow.attachEvent("onStopAgent", function() {
"""),
], marker=TABS)

# chat.html: styles + scripts after chat.js (the panel wraps chat.js events),
# and the tab strip + tab panels above the existing chat body.
patch('chat.html', [
("""	<script type="text/javascript" src="scripts/chat.js"></script>
""",
"""	<script type="text/javascript" src="scripts/chat.js"></script>

	<!-- SCRIVAR-TABS: Chat / Rules / References. Document reads/writes are done by
	     the background plugin page (the window never runs editor commands). -->
	<link rel="stylesheet" href="./resources/styles/scrivar-tabs.css">
	<script type="text/javascript" src="scripts/scrivar/docProps.js"></script>
	<script type="text/javascript" src="scripts/scrivar/context.js"></script>
	<script type="text/javascript" src="scripts/scrivar/panelModel.js"></script>
	<script type="text/javascript" src="scripts/scrivar/panel.js"></script>
	<script type="text/javascript" src="scripts/scrivar/rulesTab.js"></script>
	<script type="text/javascript" src="scripts/scrivar/referencesTab.js"></script>
"""),
("""<body style="display: flex;">
	<div id="chat_window" class="chat_window hidden">
""",
"""<body style="display: flex;">
	<!-- SCRIVAR-TABS: tab strip -->
	<div id="scrivar_tabs" class="scrivar-tabs" role="tablist" aria-label="AI">
		<button type="button" class="scrivar-tab selected" data-tab="chat" role="tab" aria-selected="true" aria-controls="chat_window"><span class="i18n">Chat</span></button>
		<button type="button" class="scrivar-tab" data-tab="rules" role="tab" aria-selected="false" aria-controls="scrivar_tab_rules" tabindex="-1"><span class="i18n">Rules</span></button>
		<button type="button" class="scrivar-tab" data-tab="references" role="tab" aria-selected="false" aria-controls="scrivar_tab_references" tabindex="-1"><span class="i18n">References</span></button>
	</div>
	<div id="scrivar_tab_rules" class="scrivar-tabpanel hidden" role="tabpanel"></div>
	<div id="scrivar_tab_references" class="scrivar-tabpanel hidden" role="tabpanel"></div>
	<div id="chat_window" class="chat_window hidden">
"""),
], marker=TABS)

PY

for f in index.html scripts/code.js scripts/engine/engine.js scripts/engine/register.js scripts/engine/library.js \
         scripts/helpers/helperFuncs.js scripts/text-annotations/spelling.js scripts/text-annotations/grammar.js \
         scripts/text-annotations/custom-annotations/custom-annotator.js; do
    grep -q SCRIVAR-RULES "$f" || { echo "ERROR: $f rules patch failed"; exit 1; }
done
for f in scripts/engine/register.js chat.html; do
    grep -q SCRIVAR-TABS "$f" || { echo "ERROR: $f tabs patch failed"; exit 1; }
done
grep -q '"onlyoffice_ai_chat_placement") || "panelRight"' scripts/engine/register.js \
    || { echo "ERROR: register.js does not default the AI panel to docked"; exit 1; }
for f in scripts/scrivar/docProps.js scripts/scrivar/context.js scripts/scrivar/panelModel.js \
         scripts/scrivar/panel.js scripts/scrivar/rulesTab.js scripts/scrivar/referencesTab.js; do
    grep -q "src=\"$f\"" chat.html || { echo "ERROR: chat.html does not load $f"; exit 1; }
done
# The panel window scripts must never run editor commands themselves (shared queue).
if grep -nE 'callCommand|executeMethod' scripts/scrivar/panel.js scripts/scrivar/rulesTab.js \
        scripts/scrivar/referencesTab.js scripts/scrivar/panelModel.js; then
    echo "ERROR: a panel window script calls the editor directly"; exit 1
fi
if grep -q 'OnlyOffice' scripts/helpers/helperFuncs.js; then echo "ERROR: helperFuncs.js still says OnlyOffice"; exit 1; fi
# Each setAction tag must reference a known action id.
if grep -ho "setAction('[a-z_]*')" scripts/engine/register.js scripts/text-annotations/*.js scripts/text-annotations/custom-annotations/*.js \
     | sed "s/setAction('\(.*\)')/\1/" | grep -vxE 'chat|rewrite|longer|shorter|summarize|fix|translate|explain|explain_link|keywords|assistant|annotate_spelling|annotate_grammar'; then
    echo "ERROR: unknown Scrivar action id tagged"; exit 1
fi
for f in scripts/code.js scripts/engine/engine.js scripts/engine/register.js scripts/engine/library.js scripts/helpers/helperFuncs.js \
         scripts/text-annotations/spelling.js scripts/text-annotations/grammar.js \
         scripts/text-annotations/custom-annotations/custom-annotator.js \
         scripts/scrivar/docProps.js scripts/scrivar/context.js scripts/scrivar/panelModel.js \
         scripts/scrivar/panel.js scripts/scrivar/rulesTab.js scripts/scrivar/referencesTab.js; do
    node --check "$f" || { echo "ERROR: $f does not parse"; exit 1; }
done

echo "patch-ai-rules done."

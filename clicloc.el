;;; clicloc.el --- Natural language Eshell commands powered by gptel -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;; Author: Phi-Long Phan
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (gptel "0.9.0"))
;; Keywords: eshell, gptel, llm
;; URL: https://github.com/philongphan/clicloc

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;;; Commentary:

;; `clicloc.el` integrates `gptel` directly into Eshell through four commands:
;;
;; - `cli PROMPT...`       Insert a generated shell/Elisp one-liner into the
;;                         next Eshell prompt without executing it.
;; - `clic [N] PROMPT...`  Same as `cli`, with the last N (default 1) Eshell
;;                         commands and their outputs attached as context.
;; - `clo PROMPT...`       Print the gptel response directly as Eshell output
;;                         (supports interactive streaming and pipe blocking).
;; - `cloc [N] PROMPT...`  Same as `clo`, with the last N (default 1) Eshell
;;                         commands and their outputs attached as context.
;;
;; Examples:
;;
;;   cli 'last 10 commits'
;;   cli last 10 commits
;;   clic 'fix that error'
;;   clic 3 'rerun the failed step with verbose output'
;;   clo 'difference between git merge and rebase'
;;   clo 'list 5 common linux signals, one per line' | grep -i kill
;;   cloc 3 'what is wrong with this program'

;;; Code:

;;; clicloc.el --- Natural language Eshell commands powered by gptel -*- lexical-binding: t; -*-

(require 'eshell)
(require 'em-prompt)
(require 'esh-io)
(require 'subr-x)
(require 'gptel)

(defvar gptel-use-tools)
(defvar gptel-tools)
(defvar gptel-use-context)
(defvar gptel-context)
(defvar gptel-include-reasoning)
(defvar gptel--request-params)
(defvar gptel--schema)
(defvar gptel-max-tokens)
(defvar gptel-cache)
(defvar gptel-track-media)
(defvar gptel--request-alist)
(declare-function gptel-abort "gptel-request" (buf))
(declare-function gptel-fsm-info "gptel-request" (fsm))
(declare-function gptel-backend-host "gptel-request" (backend))
(declare-function gptel-backend-endpoint "gptel-request" (backend))
(declare-function gptel-get-backend "gptel" (name))
(declare-function eshell-interactive-output-p "esh-io" (&optional _output-type))

;;; Customization

(defgroup clicloc nil
  "Natural language Eshell commands powered by gptel."
  :group 'eshell
  :group 'gptel
  :prefix "clicloc-")

(defcustom clicloc-cli-system-prompt
  (format
   "You are a command-line assistant running inside Emacs Eshell on %s.
Return ONLY a single executable bash or Eshell/Elisp one-liner that fulfills the user's request.
Output raw command text only:
- No explanations
- No markdown code fences
- No backticks
- No leading prompt symbol ($ or >)
- No trailing commentary"
   system-type)
  "System prompt used by `cli' and `clic'."
  :type 'string
  :group 'clicloc)

(defcustom clicloc-clo-system-prompt
  "You are a concise assistant running inside Emacs Eshell.
Answer directly in clean plain text suitable for terminal output and piping.
Avoid unnecessary preamble or markdown decoration unless it improves readability."
  "System prompt used by `clo' and `cloc'."
  :type 'string
  :group 'clicloc)

(defcustom clicloc-backend nil
  "Optional `gptel-backend' override for clicloc requests.
Can be a backend object returned by `gptel-make-*', a backend name string
resolved via `gptel-get-backend', or nil to use the active `gptel-backend'."
  :type '(choice (const :tag "Use active gptel-backend" nil)
                 (string :tag "Backend name")
                 (sexp :tag "Backend object"))
  :group 'clicloc)

(defcustom clicloc-model nil
  "Optional `gptel-model' override for clicloc requests.
When nil, the active `gptel-model' is used."
  :type '(choice (const :tag "Use active gptel-model" nil)
                 (symbol :tag "Model symbol")
                 (string :tag "Model name"))
  :group 'clicloc)

(defcustom clicloc-temperature nil
  "Optional `gptel-temperature' override for clicloc requests.
When nil, the active `gptel-temperature' is used."
  :type '(choice (const :tag "Use active gptel-temperature" nil)
                 (number :tag "Temperature"))
  :group 'clicloc)

(defcustom clicloc-max-tokens nil
  "Isolated `gptel-max-tokens' value for clicloc requests.
Does not inherit the global `gptel-max-tokens' setting."
  :type '(choice (const :tag "Backend default" nil)
                 (integer :tag "Max tokens"))
  :group 'clicloc)

(defcustom clicloc-use-tools nil
  "Isolated `gptel-use-tools' value for clicloc requests.
Defaults to nil so no tool calls are made regardless of global gptel settings."
  :type '(choice (const :tag "Disabled" nil)
                 (const :tag "Enabled" t)
                 (const :tag "Force" force))
  :group 'clicloc)

(defcustom clicloc-tools nil
  "Isolated `gptel-tools' list for clicloc requests.
Only used when `clicloc-use-tools' is non-nil."
  :type '(repeat sexp)
  :group 'clicloc)

(defcustom clicloc-use-context nil
  "Isolated `gptel-use-context' value for clicloc requests.
Defaults to nil so external `gptel' context files/buffers are never sent.
This does not affect Eshell history extraction performed by `clic'/`cloc'."
  :type '(choice (const :tag "Disabled" nil)
                 (const :tag "With system message" system)
                 (const :tag "With user prompt" user))
  :group 'clicloc)

(defcustom clicloc-context nil
  "Isolated `gptel-context' list for clicloc requests.
Only used when `clicloc-use-context' is non-nil."
  :type '(repeat sexp)
  :group 'clicloc)

(defcustom clicloc-include-reasoning nil
  "Isolated `gptel-include-reasoning' value for clicloc requests.
Defaults to nil to omit reasoning text blocks from responses."
  :type '(choice (const :tag "Omit" nil)
                 (const :tag "Ignore on subsequent turns" ignore)
                 (const :tag "Include" t)
                 (string :tag "Redirect to buffer name"))
  :group 'clicloc)

(defcustom clicloc-reasoning-effort 'low
  "Reasoning effort for clicloc requests on supported backends.
Automatically translated into `gptel--request-params' for OpenAI Responses
API (`/responses'), OpenRouter, and OpenAI Chat Completions backends.
For Anthropic, Gemini, or custom APIs, set `clicloc-request-params' directly."
  :type '(choice (const :tag "Backend/model default" nil)
                 (const :tag "None" none)
                 (const :tag "Minimal" minimal)
                 (const :tag "Low" low)
                 (const :tag "Medium" medium)
                 (const :tag "High" high)
                 (string :tag "Custom level")
                 (integer :tag "Thinking token budget (OpenRouter)"))
  :group 'clicloc)

(defcustom clicloc-request-params nil
  "Additional `gptel--request-params' plist for clicloc requests.
Merged on top of parameters derived from `clicloc-reasoning-effort'.
Does not inherit the global `gptel--request-params' setting."
  :type 'plist
  :group 'clicloc)

(defcustom clicloc-stream t
  "Whether async interactive `clo' and `cloc' requests stream output.
`cli' and `clic' always buffer the complete response before insertion so
formatting artifacts such as markdown fences can be stripped cleanly.
Blocking/piped `clo' and `cloc' requests always run non-streaming."
  :type 'boolean
  :group 'clicloc)

(defcustom clicloc-clo-blocking t
  "Controls whether `clo' and `cloc' block waiting for the response.
- `auto': Block when stdout is piped or redirected; run asynchronously
  when output goes interactively to the Eshell buffer.
- `t': Always block until the response completes.
- `nil': Always run asynchronously."
  :type '(choice (const :tag "Auto (block when piped/redirected)" auto)
                 (const :tag "Always block" t)
                 (const :tag "Always async" nil))
  :group 'clicloc)

(defcustom clicloc-debug nil
  "When non-nil, log gptel callback payloads for `clicloc--request-sync'."
  :type 'boolean
  :group 'clicloc)

(defcustom clicloc-request-timeout 60
  "Timeout in seconds for blocking `clo' and `cloc' requests."
  :type 'integer
  :group 'clicloc)

(defcustom clicloc-default-context-count 1
  "Default number of previous Eshell prompt/output turns for `clic' and `cloc'."
  :type 'natnum
  :group 'clicloc)

(defcustom clicloc-max-context-chars 12000
  "Maximum number of characters extracted from Eshell history as context.
When exceeded, the oldest text is truncated.  Set to nil for no limit."
  :type '(choice (const :tag "Unlimited" nil)
                 (integer :tag "Max characters"))
  :group 'clicloc)

(defcustom clicloc-insert-conflict-policy 'kill-ring
  "How `cli' and `clic' behave if the user has already typed at the prompt.
- `kill-ring': Leave prompt untouched, copy command to `kill-ring', notify.
- `append': Append the returned command to the current prompt input.
- `replace': Replace the current prompt input with the returned command."
  :type '(choice (const :tag "Copy to kill ring and notify" kill-ring)
                 (const :tag "Append to current input" append)
                 (const :tag "Replace current input" replace))
  :group 'clicloc)

(defcustom clicloc-pending-placeholder "[clicloc] ..."
  "Placeholder text shown in Eshell while interactive `clo'/`cloc' waits.
Set to nil or an empty string to suppress the placeholder."
  :type '(choice (const :tag "None" nil)
                 (string :tag "Placeholder text"))
  :group 'clicloc)

(defcustom clicloc-command-sanitizer #'clicloc-default-sanitize-command
  "Function called with the raw response string from `cli' or `clic'.
It should return the cleaned command string to insert into the Eshell prompt."
  :type 'function
  :group 'clicloc)

(defcustom clicloc-context-formatter #'clicloc-default-format-context
  "Function called with (CONTEXT PROMPT COUNT) to build the request prompt.
CONTEXT is the extracted Eshell history string (or nil if none was found),
PROMPT is the user request string, and COUNT is the number of turns requested."
  :type 'function
  :group 'clicloc)

;;; Argument & Context Helpers

(defun clicloc--stringify-arg (arg)
  "Convert Eshell argument ARG into a string."
  (cond
   ((stringp arg) arg)
   ((null arg) "")
   (t (format "%s" arg))))

(defun clicloc--parse-count (arg)
  "Parse ARG as a positive integer context count, or return nil."
  (cond
   ((and (integerp arg) (> arg 0)) arg)
   ((and (stringp arg)
         (string-match-p "\\`[1-9][0-9]*\\'" arg))
    (string-to-number arg))
   (t nil)))

(defun clicloc--parse-args (args allow-count)
  "Parse Eshell command ARGS.
When ALLOW-COUNT is non-nil and ARGS contains at least two elements where
the first is a positive integer (number or digits-only string), use it as
the history turn count.  Returns a cons cell (COUNT . PROMPT)."
  (unless args
    (user-error "clicloc: Please provide a prompt"))
  (let* ((maybe-count (and allow-count
                           (cdr args)
                           (clicloc--parse-count (car args))))
         (count (or maybe-count clicloc-default-context-count))
         (prompt-args (if maybe-count (cdr args) args))
         (prompt (string-trim
                  (mapconcat #'clicloc--stringify-arg prompt-args " "))))
    (when (string-empty-p prompt)
      (user-error "clicloc: Please provide a prompt"))
    (cons count prompt)))

(defun clicloc--current-prompt-start ()
  "Return the buffer position at the start of the active/last Eshell prompt."
  (save-excursion
    (cond
     ((and (boundp 'eshell-last-input-start)
           (markerp eshell-last-input-start)
           (marker-position eshell-last-input-start)
           (<= eshell-last-input-start (point-max)))
      (goto-char eshell-last-input-start)
      (let ((limit (max (point-min) (- (point) 512))))
        (if (and (boundp 'eshell-prompt-regexp)
                 (stringp eshell-prompt-regexp)
                 (looking-back eshell-prompt-regexp limit))
            (match-beginning 0)
          (line-beginning-position))))
     (t
      (goto-char (point-max))
      (if (and (boundp 'eshell-prompt-regexp)
               (stringp eshell-prompt-regexp)
               (re-search-backward eshell-prompt-regexp nil t))
          (match-beginning 0)
        (point-min))))))

(defun clicloc--prompt-position-p (pos)
  "Return non-nil if buffer position POS has Eshell prompt text properties."
  (or (eq (get-text-property pos 'field) 'prompt)
      (get-text-property pos 'read-only)))

(defun clicloc--find-previous-prompt-start (before-pos)
  "Return the start position of the Eshell prompt strictly before BEFORE-POS.
Returns nil if no earlier prompt is found."
  (save-excursion
    (goto-char before-pos)
    (let ((found nil)
          (regexp (and (boundp 'eshell-prompt-regexp) eshell-prompt-regexp)))
      (when (stringp regexp)
        (while (and (not found)
                    (re-search-backward regexp nil t))
          (let ((start (match-beginning 0)))
            (when (and (< start before-pos)
                       (or (clicloc--prompt-position-p start)
                           (and (< (1+ start) (point-max))
                                (eq (get-text-property start 'field) 'prompt))))
              (setq found start)))))
      ;; Fallback if no match passed property checks (e.g. custom prompts
      ;; without `field' or `read-only' properties).
      (when (and (not found) (stringp regexp))
        (goto-char before-pos)
        (when (re-search-backward regexp nil t)
          (setq found (match-beginning 0))))
      found)))

(defun clicloc--truncate-context (text)
  "Truncate TEXT to `clicloc-max-context-chars', preserving the newest tail."
  (if (and clicloc-max-context-chars
           (> clicloc-max-context-chars 0)
           (> (length text) clicloc-max-context-chars))
      (let* ((prefix "... [earlier output truncated]\n")
             (keep (max 0 (- clicloc-max-context-chars (length prefix)))))
        (concat prefix (substring text (- (length text) keep))))
    text))

(defun clicloc--extract-context (count)
  "Extract the last COUNT Eshell command+output turns before the active prompt.
Returns a string with no text properties, or nil if no history is available."
  (when (and count (> count 0))
    (let ((block-end (clicloc--current-prompt-start))
          (blocks nil)
          (remaining count))
      (while (and (> remaining 0)
                  (> block-end (point-min)))
        (let ((block-start (clicloc--find-previous-prompt-start block-end)))
          (if (not block-start)
              (setq remaining 0)
            (let ((chunk (string-trim-right
                          (buffer-substring-no-properties block-start block-end))))
              (unless (string-empty-p chunk)
                (push chunk blocks)))
            (setq block-end block-start)
            (setq remaining (1- remaining)))))
      (when blocks
        (clicloc--truncate-context (string-join blocks "\n\n"))))))

(defun clicloc-default-format-context (context prompt count)
  "Format CONTEXT and PROMPT for a COUNT-turn context request."
  (if (and context (not (string-empty-p context)))
      (format "Here is the recent Eshell session history (last %d command%s):\n%s\n\nUser request:\n%s"
              count
              (if (= count 1) "" "s")
              context
              prompt)
    prompt))

;;; Output Detection & Sanitization

(defun clicloc--output-redirected-p ()
  "Return non-nil if Eshell stdout is currently piped or redirected."
  (or (and (boundp 'eshell-in-pipeline-p)
           (memq eshell-in-pipeline-p '(first t)))
      (and (fboundp 'eshell-interactive-output-p)
           (not (eshell-interactive-output-p)))
      (and (boundp 'eshell-current-handles)
           (vectorp eshell-current-handles)
           (let* ((idx (if (boundp 'eshell-output-handle)
                           eshell-output-handle
                         1))
                  (out (and (< idx (length eshell-current-handles))
                            (aref eshell-current-handles idx))))
             (and (consp out)
                  (not (eq (car out) t)))))))

(defun clicloc--clo-blocking-p ()
  "Return non-nil if the current `clo'/`cloc' invocation should block."
  (pcase clicloc-clo-blocking
    ('t t)
    ('nil nil)
    ('auto (clicloc--output-redirected-p))
    (_ (clicloc--output-redirected-p))))

(defun clicloc-default-sanitize-command (response)
  "Clean markdown fences, outer backticks, and leading prompt symbols from RESPONSE."
  (let ((cmd (string-trim (or response ""))))
    ;; Strip fenced code blocks like ```bash ... ```
    (when (string-match
           "\\````[^ \t\n]*[ \t]*\n?\\(\\(?:.\\|\n\\)*?\\)\n?```\\'"
           cmd)
      (setq cmd (string-trim (match-string 1 cmd))))
    ;; Strip a single pair of outer backticks only if no backticks occur inside
    ;; (preserves shell command substitution such as `date`).
    (when (string-match "\\``\\([^`]+\\)`\\'" cmd)
      (setq cmd (string-trim (match-string 1 cmd))))
    ;; Strip accidental leading shell prompt markers ("$ " or "> "),
    ;; while preserving variable expansions such as "$HOME".
    (when (string-match "\\`[$>] +" cmd)
      (setq cmd (string-trim-left (substring cmd (match-end 0)))))
    cmd))

(defun clicloc--sanitize-command (response)
  "Sanitize command RESPONSE using `clicloc-command-sanitizer'."
  (funcall (or clicloc-command-sanitizer #'clicloc-default-sanitize-command)
           response))

;;; gptel Isolation & Dispatch

(defun clicloc--resolve-backend ()
  "Resolve `clicloc-backend' to a backend object or fallback to `gptel-backend'."
  (cond
   ((null clicloc-backend) gptel-backend)
   ((stringp clicloc-backend)
    (if (fboundp 'gptel-get-backend)
        (or (gptel-get-backend clicloc-backend)
            (user-error "clicloc: Unknown gptel backend: %s" clicloc-backend))
      gptel-backend))
   (t clicloc-backend)))

(defun clicloc--merge-plists (&rest plists)
  "Return a new plist merging PLISTS left to right; later values win."
  (let ((result nil))
    (dolist (plist plists result)
      (while plist
        (setq result (plist-put result (car plist) (cadr plist)))
        (setq plist (cddr plist))))))

(defun clicloc--reasoning-effort-params (backend model)
  "Return API request params plist for `clicloc-reasoning-effort'.
BACKEND is the resolved `gptel-backend' and MODEL is the resolved `gptel-model'."
  (when clicloc-reasoning-effort
    (let* ((caps (and (symbolp model) (get model :capabilities)))
           (reasoning-p (or (null caps) (memq 'reasoning caps)))
           (effort-str (if (symbolp clicloc-reasoning-effort)
                           (symbol-name clicloc-reasoning-effort)
                         (format "%s" clicloc-reasoning-effort)))
           (type (type-of backend))
           (host (if (fboundp 'gptel-backend-host)
                     (or (gptel-backend-host backend) "")
                   ""))
           (endpoint (if (fboundp 'gptel-backend-endpoint)
                         (or (gptel-backend-endpoint backend) "")
                       "")))
      (cond
       ((not reasoning-p) nil)
       ;; OpenAI Responses API (including OAuth / Azure Responses endpoints).
       ((or (eq type 'gptel-openai-responses)
            (string-match-p "/responses\\'" endpoint))
        (unless (integerp clicloc-reasoning-effort)
          `(:reasoning (:effort ,effort-str))))
       ;; OpenRouter unified reasoning parameter.
       ((string-match-p "openrouter\\.ai" host)
        (if (integerp clicloc-reasoning-effort)
            `(:reasoning (:max_tokens ,clicloc-reasoning-effort))
          `(:reasoning (:effort ,effort-str))))
       ;; OpenAI Chat Completions compatible backends.
       ((eq type 'gptel-openai)
        (unless (integerp clicloc-reasoning-effort)
          `(:reasoning_effort ,effort-str)))
       ;; Anthropic / Gemini / others: use `clicloc-request-params' explicitly
       ;; so we never send an unsupported parameter or clobber nested plists.
       (t nil)))))

(defun clicloc--resolve-request-params (backend model)
  "Build the isolated `gptel--request-params' plist for BACKEND and MODEL."
  (clicloc--merge-plists
   (clicloc--reasoning-effort-params backend model)
   clicloc-request-params))

(defun clicloc--make-request-buffer ()
  "Create a temporary buffer with isolated `gptel' settings for clicloc.
Reads fallback backend/model/temperature from the current buffer first, then
sets all request-shaping `gptel-*' variables buffer-locally inside the
returned buffer so global or Eshell-local `gptel' settings do not leak."
  (let* ((backend (clicloc--resolve-backend))
         (model (or clicloc-model gptel-model))
         (temperature (or clicloc-temperature gptel-temperature))
         (max-tokens clicloc-max-tokens)
         (req-params (clicloc--resolve-request-params backend model))
         (req-buf (generate-new-buffer " *clicloc-req*")))
    (with-current-buffer req-buf
      (setq-local gptel-backend backend)
      (setq-local gptel-model model)
      (setq-local gptel-temperature temperature)
      (setq-local gptel-max-tokens max-tokens)
      (setq-local gptel-use-tools clicloc-use-tools)
      (setq-local gptel-tools clicloc-tools)
      (setq-local gptel-use-context clicloc-use-context)
      (setq-local gptel-context clicloc-context)
      (setq-local gptel-include-reasoning clicloc-include-reasoning)
      (setq-local gptel--request-params req-params)
      (setq-local gptel--schema nil)
      (setq-local gptel-cache nil)
      (setq-local gptel-track-media nil))
    req-buf))

(defun clicloc--format-error (info)
  "Extract a readable error description from gptel callback INFO plist."
  (let ((status (and (listp info) (plist-get info :status)))
        (http-status (and (listp info) (plist-get info :http-status)))
        (err (and (listp info) (plist-get info :error))))
    (cond
     ((stringp err) err)
     ((and err (listp err)) (or (plist-get err :message) (format "%S" err)))
     ((and (stringp status) (member http-status '("200" "100")))
      (format "%s (empty response from model)" status))
     ((stringp status) status)
     (t "Unknown error"))))

(defun clicloc--sync-request-pending-p (buf)
  "Return non-nil if `gptel--request-alist' tracks an active request for BUF."
  (and (boundp 'gptel--request-alist)
       (fboundp 'gptel-fsm-info)
       (let ((found nil))
         (dolist (entry gptel--request-alist found)
           (let ((fsm (car-safe (cdr-safe entry))))
             (when (and fsm
                        (eq (plist-get (gptel-fsm-info fsm) :buffer) buf))
               (setq found t)))))))

(defun clicloc--request-async (prompt system stream callback)
  "Dispatch an isolated asynchronous `gptel-request' for PROMPT with SYSTEM.
Calls CALLBACK with gptel's `(RESPONSE INFO)` arguments.  When STREAM is
non-nil, streaming chunks are passed through to CALLBACK."
  (let ((req-buf (clicloc--make-request-buffer)))
    (when clicloc-debug
      (message "clicloc: send tools=%S context=%S include-reasoning=%S params=%S"
               (buffer-local-value 'gptel-use-tools req-buf)
               (buffer-local-value 'gptel-use-context req-buf)
               (buffer-local-value 'gptel-include-reasoning req-buf)
               (buffer-local-value 'gptel--request-params req-buf)))
    (condition-case err
        (with-current-buffer req-buf
          (gptel-request prompt
            :buffer req-buf
            :system system
            :stream stream
            :context nil
            :callback
            (lambda (response info)
              (let ((terminal (or (and (stringp response)
                                       (not (and stream (plist-get info :stream))))
                                  (eq response t)
                                  (eq response 'abort)
                                  (and (not (consp response))
                                       (not (stringp response))))))
                (unwind-protect
                    (funcall callback response info)
                  (when (and terminal (buffer-live-p req-buf))
                    (kill-buffer req-buf)))))))
      (error
       (when (buffer-live-p req-buf)
         (kill-buffer req-buf))
       (signal (car err) (cdr err))))))

(defun clicloc--request-sync (prompt system)
  "Send PROMPT with SYSTEM synchronously via an isolated `gptel-request'.
Blocks up to `clicloc-request-timeout' seconds while pumping process output.
Returns the response string, or signals an error on failure, timeout, or quit."
  (let ((done nil)
        (answer nil)
        (chunks nil)
        (err-msg nil)
        (saw-reasoning nil)
        (saw-tool-call nil)
        (last-info nil)
        (tracked nil)
        (start-time (float-time))
        (req-buf (clicloc--make-request-buffer)))
    (unwind-protect
        (progn
          (when clicloc-debug
            (message "clicloc: send tools=%S context=%S include-reasoning=%S params=%S"
                     (buffer-local-value 'gptel-use-tools req-buf)
                     (buffer-local-value 'gptel-use-context req-buf)
                     (buffer-local-value 'gptel-include-reasoning req-buf)
                     (buffer-local-value 'gptel--request-params req-buf)))
          (with-current-buffer req-buf
            (gptel-request prompt
              :buffer req-buf
              :system system
              :stream nil
              :context nil
              :callback
              (lambda (response info)
                (setq last-info info)
                (when clicloc-debug
                  (message "clicloc: response=%S status=%S http=%S stream=%S error=%S stop=%S"
                           response
                           (and (listp info) (plist-get info :status))
                           (and (listp info) (plist-get info :http-status))
                           (and (listp info) (plist-get info :stream))
                           (and (listp info) (plist-get info :error))
                           (and (listp info) (plist-get info :stop-reason))))
                (cond
                 ;; Ignore reasoning / tool-call callbacks from thinking models.
                 ((consp response)
                  (pcase (car response)
                    ('reasoning (setq saw-reasoning t))
                    ('tool-call (setq saw-tool-call t))))
                 ;; Complete non-streaming response, or chunk if backend streams.
                 ((stringp response)
                  (if (plist-get info :stream)
                      (push response chunks)
                    (setq answer response
                          done t)))
                 ;; Stream completion marker.
                 ((eq response t)
                  (when chunks
                    (setq answer (apply #'concat (nreverse chunks))))
                  (setq done t))
                 ((eq response 'abort)
                  (setq err-msg "Request aborted"
                        done t))
                 (t
                  (setq err-msg (clicloc--format-error info)
                        done t))))))
          (setq tracked (clicloc--sync-request-pending-p req-buf))
          (let ((completed
                 (with-local-quit
                   (while (not done)
                     (cond
                      ((and clicloc-request-timeout
                            (> clicloc-request-timeout 0)
                            (> (- (float-time) start-time)
                               clicloc-request-timeout))
                       (setq err-msg (format "Request timed out after %ds"
                                             clicloc-request-timeout)
                             done t))
                      (t
                       (accept-process-output nil 0.05)
                       (when (and (not done)
                                  tracked
                                  saw-reasoning
                                  (not saw-tool-call)
                                  (not (clicloc--sync-request-pending-p req-buf)))
                         (setq err-msg
                               (format "Model returned reasoning only without final text (%s)"
                                       (or (and (listp last-info)
                                                (plist-get last-info :status))
                                           "no status"))
                               done t)))))
                   t)))
            (unless completed
              (when (and (fboundp 'gptel-abort) (buffer-live-p req-buf))
                (ignore-errors (gptel-abort req-buf)))
              (user-error "clicloc: Request aborted")))
          (when err-msg
            (error "clicloc: %s" err-msg))
          (or answer ""))
      (when (buffer-live-p req-buf)
        (kill-buffer req-buf)))))

;;; Eshell Output & Prompt Insertion

(defun clicloc--eshell-prompt-ready-p ()
  "Return non-nil if the current Eshell buffer appears ready at a prompt."
  (save-excursion
    (goto-char (point-max))
    (let ((limit (max (point-min) (- (point) 512))))
      (or (and (boundp 'eshell-prompt-regexp)
               (stringp eshell-prompt-regexp)
               (save-excursion
                 (eshell-bol)
                 (looking-back eshell-prompt-regexp limit)))
          (eq (get-text-property (max (point-min) (1- (point))) 'field)
              'prompt)))))

(defun clicloc--insert-into-prompt (buffer command &optional retries)
  "Insert COMMAND into BUFFER's active Eshell prompt without executing it.
If Eshell has not finished emitting the prompt yet, defer briefly up to
RETRIES times."
  (let ((remaining (or retries 20)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (if (and (> remaining 0)
                 (not (clicloc--eshell-prompt-ready-p)))
            (run-at-time 0.02 nil #'clicloc--insert-into-prompt
                         buffer command (1- remaining))
          (let* ((prompt-end (save-excursion
                               (goto-char (point-max))
                               (eshell-bol)
                               (point)))
                 (existing (buffer-substring-no-properties
                            prompt-end (point-max)))
                 (has-input (not (string-empty-p (string-trim existing)))))
            (cond
             ((not has-input)
              (goto-char (point-max))
              (insert command))
             ((eq clicloc-insert-conflict-policy 'append)
              (goto-char (point-max))
              (insert command))
             ((eq clicloc-insert-conflict-policy 'replace)
              (delete-region prompt-end (point-max))
              (insert command))
             (t
              (kill-new command)
              (message "clicloc: Active prompt not empty; copied to kill ring: %s"
                       command)))
            (unless (get-buffer-window buffer 'visible)
              (message "clicloc: Inserted command in %s" (buffer-name buffer)))))))))

(defun clicloc--run-cli (prompt system)
  "Run an async command-generation request for PROMPT using SYSTEM prompt."
  (let ((buf (current-buffer)))
    (message "clicloc: Requesting command...")
    (clicloc--request-async
     prompt
     system
     nil
     (lambda (response info)
       (cond
        ;; Ignore reasoning / tool-call callbacks from thinking models.
        ((consp response) nil)
        ((stringp response)
         (let ((cmd (clicloc--sanitize-command response)))
           (if (string-empty-p cmd)
               (message "clicloc: Model returned an empty command")
             (clicloc--insert-into-prompt buf cmd))))
        ((eq response t) nil)
        ((eq response 'abort)
         (message "clicloc: Request aborted"))
        (t
         (message "clicloc: Request failed: %s"
                  (clicloc--format-error info))))))))

(defun clicloc--create-output-region ()
  "Insert optional placeholder output and return (START-MARKER . END-MARKER).
The trailing newline is placed after END-MARKER so Eshell's next prompt
remains strictly after the dynamic output region."
  (let ((placeholder (or clicloc-pending-placeholder ""))
        (inhibit-read-only t)
        start end)
    (save-excursion
      (goto-char (point-max))
      (unless (bolp)
        (insert "\n"))
      (setq start (copy-marker (point) nil))
      (unless (string-empty-p placeholder)
        (insert placeholder))
      (setq end (copy-marker (point) t))
      (insert "\n"))
    (cons start end)))

(defun clicloc--replace-output-region (buffer start end text)
  "Replace text between START and END markers in BUFFER with TEXT."
  (when (and (buffer-live-p buffer)
             (marker-position start)
             (marker-position end))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (save-excursion
          (delete-region start end)
          (goto-char start)
          (insert text))))))

(defun clicloc--append-output-region (buffer end text)
  "Insert TEXT at END marker in BUFFER."
  (when (and (buffer-live-p buffer)
             (marker-position end))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (save-excursion
          (goto-char end)
          (insert text))))))

(defun clicloc--trim-trailing-newline-at-end (buffer start end)
  "Remove a single redundant trailing newline between START and END in BUFFER."
  (when (and (buffer-live-p buffer)
             (marker-position start)
             (marker-position end)
             (> (marker-position end) (marker-position start)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (save-excursion
          (goto-char end)
          (when (eq (char-before) ?\n)
            (delete-char -1)))))))

(defun clicloc--release-markers (start end)
  "Release markers START and END."
  (when (markerp start) (set-marker start nil))
  (when (markerp end) (set-marker end nil)))

(defun clicloc--run-clo (prompt system)
  "Run an output request for PROMPT using SYSTEM prompt.
Blocks and prints via `eshell-print' when `clicloc--clo-blocking-p' is
non-nil; otherwise streams or inserts asynchronously above the next prompt."
  (if (clicloc--clo-blocking-p)
      (condition-case err
          (let ((result (clicloc--request-sync prompt system)))
            (if (fboundp 'eshell-print)
                (eshell-print
                 (if (or (string-empty-p result)
                         (string-suffix-p "\n" result))
                     result
                   (concat result "\n")))
              (princ result))
            nil)
        (error
         (if (fboundp 'eshell-error)
             (eshell-error (concat (error-message-string err) "\n"))
           (message "%s" (error-message-string err)))
         nil))
    (let* ((buf (current-buffer))
           (stream clicloc-stream)
           (markers (clicloc--create-output-region))
           (start (car markers))
           (end (cdr markers))
           (first-chunk t))
      (clicloc--request-async
       prompt
       system
       stream
       (lambda (response info)
         (cond
          ;; Ignore reasoning chunks from thinking models to keep shell clean.
          ((consp response) nil)
          ;; Streaming text chunk or complete non-streaming response.
          ((stringp response)
           (if (and stream (plist-get info :stream))
               (progn
                 (if first-chunk
                     (progn
                       (setq first-chunk nil)
                       (clicloc--replace-output-region buf start end response))
                   (clicloc--append-output-region buf end response)))
             (clicloc--replace-output-region
              buf start end (string-trim-right response "\n+"))
             (clicloc--release-markers start end)))
          ;; Stream completion signal.
          ((eq response t)
           (clicloc--trim-trailing-newline-at-end buf start end)
           (clicloc--release-markers start end))
          ;; Aborted request.
          ((eq response 'abort)
           (clicloc--replace-output-region
            buf start end "[clicloc: Request aborted]")
           (clicloc--release-markers start end))
          ;; Error response.
          (t
           (clicloc--replace-output-region
            buf start end
            (format "[clicloc error: %s]" (clicloc--format-error info)))
           (clicloc--release-markers start end)))))
      nil)))

(defun clicloc--build-context-prompt (count prompt)
  "Extract COUNT turns of Eshell history and combine with PROMPT."
  (let ((context (clicloc--extract-context count)))
    (funcall (or clicloc-context-formatter #'clicloc-default-format-context)
             context prompt count)))

;;; Eshell Commands

;;;###autoload
(defun eshell/cli (&rest args)
  "Ask gptel for a one-liner command matching ARGS and insert it at the prompt.
The returned command is inserted without executing so you can edit it first."
  (let* ((parsed (clicloc--parse-args args nil))
         (prompt (cdr parsed)))
    (clicloc--run-cli prompt clicloc-cli-system-prompt)
    nil))

;;;###autoload
(defun eshell/clic (&rest args)
  "Like `eshell/cli', including the last N Eshell commands and outputs as context.
If the first argument is a positive integer (and more arguments follow), it
specifies how many previous turns to include; otherwise
`clicloc-default-context-count' is used."
  (let* ((parsed (clicloc--parse-args args t))
         (count (car parsed))
         (prompt (cdr parsed))
         (full-prompt (clicloc--build-context-prompt count prompt)))
    (clicloc--run-cli full-prompt clicloc-cli-system-prompt)
    nil))

;;;###autoload
(defun eshell/clo (&rest args)
  "Ask gptel a question described by ARGS and print the answer in Eshell.
Runs synchronously by default; controlled by `clicloc-clo-blocking'."
  (let* ((parsed (clicloc--parse-args args nil))
         (prompt (cdr parsed)))
    (clicloc--run-clo prompt clicloc-clo-system-prompt)))

;;;###autoload
(defun eshell/cloc (&rest args)
  "Like `eshell/clo', including the last N Eshell commands and outputs as context.
If the first argument is a positive integer (and more arguments follow), it
specifies how many previous turns to include; otherwise
`clicloc-default-context-count' is used."
  (let* ((parsed (clicloc--parse-args args t))
         (count (car parsed))
         (prompt (cdr parsed))
         (full-prompt (clicloc--build-context-prompt count prompt)))
    (clicloc--run-clo full-prompt clicloc-clo-system-prompt)))

(provide 'clicloc)
;;; clicloc.el ends here

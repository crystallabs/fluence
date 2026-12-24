.container-fluid
  .row
    .col
      == render_template "pages/_page_menu.slang"

    .col-sm-8
      .row
        .col-12
          - if writable
            / For "Save and continue", filled in and shown by the script.
            .alert.alert-danger.py-2#conflict-notice role="alert" hidden=conflict.nil?
              strong = conflict
              |  Your text has not been saved, but is still in the editor. The 
              a href="#{page.url}?history" target="_blank" history of the page
              |  shows what has changed. Saving again replaces the current version by yours; or
              button.btn.btn-sm.btn-outline-secondary.ms-2 type="button" onclick="Fluence.editor.discardDraft()" Discard my text
            .alert.alert-warning.py-2#draft-notice role="alert" hidden="hidden"
              | The editor shows an unsaved draft of this page from an earlier visit. 
              span#draft-outdated hidden="hidden"
                | The page has been changed since then. 
              | Save it, or
              button.btn.btn-sm.btn-outline-secondary.ms-2 type="button" onclick="Fluence.editor.discardDraft()" Discard draft
            form#edit-page.invisible method="post"
              input type="hidden" name="authenticity_token" value=csrf_token
              / Browsers may fill in the value from before a reload otherwise.
              input type="hidden" name="base" value=base autocomplete="off"
              fieldset
                / HTML drops a line break at the start, so there is one to drop.
                textarea.form-control name="body" = "\n#{body}"
            / What the editor shows in view mode until the text is changed.
            template#page-html
              == body_html
          - else
            #page-body
              == body_html
        .col-6
          h6.section-title.mt-3 New Attachment
          - if writable
            / Submitted by Fluence.upload over fetch, which sends the CSRF
            / token in a header (multipart bodies are not searched for it).
            form#upload action="#{Fluence::OPTIONS.media_prefix}/upload" method="post" enctype="multipart/form-data" data-pagename="#{page.name}" onsubmit="return Fluence.upload(this)"
              input.form-control.form-control-sm.my-1 type="file" name="file" multiple="multiple" required="required"
              button.btn.btn-sm.btn-primary type="submit" Upload
          - else
            p.small.text-body-secondary Insufficient permission to upload new attachments.
        .col-6
          h6.section-title.mt-3 Attachments
          / Directory entries (attachments of subpages) carry no entry and are skipped.
          - attachments = media.children1.values.compact_map(&.[1]).select { |m| Fluence::ACL.permitted?(current_user, m.url, Acl::Perm::Read) }
          form#manage-attachments method="post"
            - if writable
              input type="hidden" name="authenticity_token" value=csrf_token
            / Shown while the list is empty; uploads made on the page hide it.
            - if attachments.empty?
              .small.text-body-secondary#no-attachments None.
            - else
              .small.text-body-secondary#no-attachments hidden="hidden" None.
            ul#attachments.list-unstyled.mb-0
              - attachments.each do |m|
                - filename = m.title
                li.d-flex.align-items-center.mb-1
                  a.me-auto.text-break href="#{m.url}" = filename
                  - if writable
                    input type="hidden" name="media-name" value="#{filename}"
                    button.btn.btn-sm.btn-outline-danger.py-0.ms-2 name="delete" value="Delete" type="submit" formaction="#{Fluence::OPTIONS.media_prefix}/#{page.name}/#{filename}" onclick="return Fluence.deleteAttachment(this, '#{filename}')" Delete
    #sidebar.col
      - if writable
        section#page-content
          h6.section-title Page Content
          .d-flex.gap-2
            button.btn.btn-sm.btn-outline-success.flex-fill type="button" id="button_toggle" onclick="Fluence.editor.togglePreview()" View
            button.btn.btn-sm.btn-success.flex-fill name="save" id="button_save" type="submit" value="save" form="edit-page" Save
          #edit-extras
            input.form-control.form-control-sm.mt-2 type="text" name="summary" id="input-summary" form="edit-page" placeholder="Change summary (optional)" maxlength="500" autocomplete="off"
            .d-flex.align-items-center.gap-2.mt-2
              button.btn.btn-sm.btn-outline-success.text-nowrap name="continue" value="1" type="submit" form="edit-page" onclick="return Fluence.editor.saveAndContinue(this.form)" Save and continue
              span.small.text-body-secondary#save-status
      - if exists
        section#page-history-link
          h6.section-title History
          .small
            - if last_commit
              = "Last changed #{last_commit.time.to_s("%Y-%m-%d %H:%M")} by #{last_commit.author}."
            a.ms-1 href="#{page.url}?history" View history
        section#page-toc
          h6.section-title Table of Contents
          - if page.toc.empty?
            .small.text-body-secondary No headings.
          - else
            == add_toc page.toc
        section#page-intlinks
          h6.section-title Internal Links
          - if page.intlinks.empty?
            .small.text-body-secondary None.
          - else
            ol
              - titles = flatten_tree(tree).to_h { |node| {node.name, node.title} }
              - page.intlinks.each do |_, name|
                li
                  a href="#{Fluence::OPTIONS.pages_prefix}/#{name}" = titles[name]? || ::File.basename(name)
        - if writable
          section#page-management
            h6.section-title
              a.section-toggle.collapsed data-bs-toggle="collapse" href="#page-management-body" role="button" aria-expanded="false" aria-controls="page-management-body" Page Management
            #page-management-body.collapse
              form#manage-page method="post"
                input type="hidden" name="authenticity_token" value=csrf_token
                .input-group.input-group-sm
                  span.input-group-text id="label-page-name" Page name
                  input.form-control type="text" id="input-page-name" name="input-page-name" aria-describedby="label-page-name" value="#{page.name}"
                .form-check.mt-2
                  input.form-check-input type="checkbox" id="input-page-subtree" name="input-page-subtree"
                  label.form-check-label for="input-page-subtree" With subpages
                .form-check
                  input.form-check-input type="checkbox" id="input-page-intlinks" name="input-page-intlinks"
                  label.form-check-label for="input-page-intlinks" Update links in other pages
                .d-flex.gap-2.mt-2
                  button.btn.btn-sm.btn-warning.flex-fill name="rename" type="submit" value="rename" onclick="return Fluence.editor.confirmRename()" Rename
                  button.btn.btn-sm.btn-danger.flex-fill name="delete" type="submit" value="delete" onclick="return confirm('Really delete page `#{page.name}`?')" Delete
        section#page-permissions
          h6.section-title Page Permissions
          table.table.table-sm.small.mb-0
            tr
              th.fw-normal.text-body-secondary Read
              td = groups_read.join ", "
            tr
              th.fw-normal.text-body-secondary Write
              td = groups_write.join ", "
      - else
        section#page-missing
          h6.section-title Page
          - if writable
            .small.text-body-secondary This page does not exist yet. Click Save to create it.
          - else
            .small.text-body-secondary This page does not exist yet.
script
  - if writable
    = "Fluence.editor.init(#{open_in_edit});"
  - else
    = "Fluence.highlight(document);"

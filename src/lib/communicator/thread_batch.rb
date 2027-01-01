module Communicator
  module ThreadBatch
    DOCUMENT_LIMIT = 3
    POLL_LIMIT = 3

    private

    def poll_menu(menu, chat)
      network = @hub.direct_network(chat)
      return unless network && @hub.poll_supported?(chat)
      menu.option(Language.text("Polls…")) { operate(:message_batch) { |step| open_batch(chat, network, nil, true, step) } }
    end

    def open_batch(chat, network, kind, polls, step)
      reply_to = @reply_to if kind
      check = proc do
        check_batch_recipient(chat, network, reply_to: reply_to)
        raise Failure.new(:unavailable) if kind && !document_available?
      end
      check.call
      editor = AttachmentList.new(chat, kind, polls, @hub)
      pick = proc do |type|
        check.call
        if type == :poll
          raise Failure.new(:unavailable) unless @hub.poll_supported?(@chat)
          item = compose_poll(network)
        else
          item = media_choice(step, :media_selection) { pick_document(media_kind: type) }
          if item && (!item.is_a?(Document) || item.media_kind != type)
            raise Failure.new(:format)
          end
        end
        check.call
        item
      end
      refresh_needed = false
      submit = proc do |selection|
        check.call
        queue = selection.queue
        files = queue.grep(Document)
        caption = selection.caption
        if caption && files.empty?
          alert(Language.text("Add a file for the caption or remove the text. A poll has its own question."))
          next false
        end
        if (changed = files.index { |file| !file.valid? })
          alert(Language.text("The file %{file} has changed or is unavailable. Remove it and add it again.") %
            { file: Document.selection_labels(files)[changed] })
          next false
        end
        @hub.validate_caption!(chat, kind, caption)
        media_detail(:attachment_type, :ok, kind: kind || :poll, total: queue.size,
          has_caption: !!caption, size_bucket: Diagnostics.size_bucket(files.sum(&:size)))
        prompt = attachment_prompt(queue, chat, network, kind, caption)
        next false unless media_consent(step, prompt)
        check.call
        if kind == :image || kind == :video
          result = files.one? ? @hub.send_document(@chat, files.first, caption: caption) :
            @hub.send_album(@chat, files, caption: caption)
          selection.caption_sent(result)
          true
        else
          before = queue.size
          complete = send_batch(selection, chat, network, step, reply_to: reply_to)
          refresh_needed ||= !complete && queue.size < before
          complete
        end
      rescue MessageLimits::TooLong => e
        step.result = e.reason
        selection.focus_caption
        alert(e.hint)
        false
      rescue Failure => e
        # Only known pre-send failures may return to the same album.
        raise unless %i[format album_limit media_storage media_kind_unsupported caption_unsupported
          td_photo_limits td_video_format].include?(e.reason)
        step.result = e.reason
        media_detail(:media_send, e.reason, error: e, retry: false)
        alert(@view.error_text(e.reason))
        false
      end
      sent = editor.run(pick: pick, submit: submit)
      step.result = sent ? (editor.warning || :ok) : (step.result || :cancelled)
      if sent && valid?
        show_sent
      elsif refresh_needed && !@closed && valid?
        refresh_partial_batch(network)
      end
      alert(@view.error_text(editor.warning)) if editor.warning
    end

    def refresh_partial_batch(network)
      load_page(quiet: true)
    rescue Failure => e
      @hub.diagnostics.detail(:send_display, :sync_failed, network: network, error: e, handled: true)
    end

    def attachment_prompt(queue, chat, network, kind, caption)
      prompt = if queue.one? && queue.first.is_a?(Document)
        single_file_prompt(chat, queue.first)
      elsif kind == :image || kind == :video
        album_prompt(chat, queue)
      else
        batch_prompt(queue, chat, network)
      end
      return prompt unless caption
      note = if kind == :document && queue.grep(Document).size > 1
        Language.text("The caption will only be attached to the first document.")
      else
        Language.text("The message includes a caption.")
      end
      [prompt, note].join(" ")
    end

    def compose_poll(network)
      maximum, count = Poll::LIMITS.fetch(network)
      question = EditBox.new(Language.text("Question"), type: 0, text: "", max_length: maximum, detect_text_links: false)
      header = Language.text("Answers, one per line. Enter 2 to %{count} answers of up to 100 characters each.") % { count: count }
      choices = EditBox.new(header, type: EditBox::Flags::MultiLine, text: "", max_length: count * 102, detect_text_links: false)
      multiple = if network == "messenger"
        Static.new(Language.text("Messenger allows multiple answers."))
      else
        CheckBox.new(Language.text("Allow multiple answers"), checked: false)
      end
      add = Button.new(Language.text("Add to queue"))
      cancel = Button.new(Language.text("Cancel"))
      form = Form.new([question, choices, multiple, add, cancel], quiet: true)
      form.accept_button = add
      form.cancel_button = cancel
      cancel.on(:press) { form.resume }
      poll = nil
      add.on(:press) do
        text = question.text.strip
        options = choices.text.split(/\r\n?|\n/).map { |option| option.strip.freeze }
        several = network == "messenger" || multiple.checked
        unless Poll.valid?(network, text, options, several)
          alert(Language.text("Enter a question and 2 to %{count} different answers. Each answer can contain up to 100 characters.") % { count: count })
          form.index = text.empty? || text.length > maximum ? question : choices
          next
        end
        poll = Poll.new(question: text.freeze, options: options.freeze, multiple: several)
        form.resume
      end
      form.wait
      poll
    end

    def batch_label(item)
      if item.is_a?(Document)
        Language.text("Document. %{name}. Size %{size}.") % { name: item.name, size: MediaSize.text(item.size) }
      else
        Language.text("Poll. %{question} Answers. %{count}.") % { question: item.question, count: item.options.length }
      end
    end

    def batch_prompt(queue, chat, network)
      lines = [Language.text("Send each item separately to the conversation %{chat}? Items in the queue. %{count}.") %
        { chat: @view.chat_name(chat), count: queue.length }]
      lines.concat(queue.map { |item| batch_label(item) })
      lines << Language.text("Recipients will receive the documents with their original file names and metadata.") if queue.any?(Document)
      if queue.any?(Poll)
        lines << (network == "telegram" ? Language.text("Polls are anonymous.") : Language.text("Other participants can see how each person votes."))
      end
      lines << Language.text("The draft and quoted message will remain in the conversation window.")
      lines.join(" ")
    end

    def check_batch_recipient(chat, network, reply_to: nil)
      check_document_recipient(chat)
      raise Failure.new(:unavailable) if @closed || @reply_to != reply_to || !@edit || @hub.direct_network(@chat) != network
    end

    def send_batch(selection, chat, network, step, reply_to: nil)
      queue = selection.queue
      initial = queue.length
      log = @hub.diagnostics
      log.detail(:batch_send, :start, network: network, total: initial)
      until queue.empty?
        check_batch_recipient(chat, network, reply_to: reply_to)
        item = queue.first
        raise Failure.new(:unavailable) if item.is_a?(Document) && !document_available?
        kind = item.is_a?(Document) ? item.media_kind : :poll
        log.detail(:batch_send, :pending, network: network, kind: kind, completed: initial - queue.length, remaining: queue.size)
        if item.is_a?(Document)
          result = @hub.send_document(@chat, item, caption: selection.caption)
          selection.caption_sent(result)
        else
          @hub.send_poll(@chat, item)
        end
        queue.shift
        log.detail(:batch_send, :ok, network: network, kind: kind, completed: initial - queue.length, remaining: queue.size)
      end
      true
    rescue Failure => e
      step.result = e.reason
      done = initial - queue.length
      reason = e.is_a?(MessageLimits::TooLong) ? e.hint : @view.error_text(e.reason)
      if e.reason == :uncertain
        uncertain = queue.shift
        selection.caption_sent(nil) if uncertain.is_a?(Document)
        reason = Language.text("Could not confirm that the next item was sent. It has been removed from the queue. Check the conversation.")
      end
      log.detail(:batch_send, e.reason, network: network, completed: done, total: initial, remaining: queue.size,
        unconfirmed: e.reason == :uncertain, error: e)
      alert(Language.text("Sending paused. Sent %{done} of %{all}. %{reason}") % { done: done, all: initial, reason: reason })
      false
    end
  end
end

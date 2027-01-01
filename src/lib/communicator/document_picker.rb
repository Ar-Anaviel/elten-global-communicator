# frozen_string_literal: true

module Communicator
  class DocumentPicker
    def pick(media_kind:)
      @kind = media_kind
      @extensions = Document::TYPES_BY_KIND.fetch(media_kind)
      tree = file_tree(@extensions)
      select = Button.new(Language.text("Choose a file"))
      cancel = Button.new(Language.text("Cancel"))
      form = Form.new([tree, select, cancel], quiet: true)
      form.accept_button = select
      form.cancel_button = cancel
      selected = nil
      select.on(:press) do
        selected = read_file(tree.selected)
        form.resume if selected
      end
      cancel.on(:press) { form.resume }
      form.wait
      selected
    ensure
      tree&.close_preview
    end

    private

    def file_tree(extensions)
      title = case @kind
      when :image then Language.text("Choose a photo")
      when :video then Language.text("Choose a video")
      else Language.text("Choose a document")
      end
      FilesTree.new(title, extensions: extensions, quiet: true, handle_file_previews: true)
    end

    def read_file(path)
      if path.is_a?(String) && path.valid_encoding? && !path.include?("\0") &&
          Document.valid_name?(File.basename(path), @extensions) && (file = Document.read(path, defer: true))
        return file.as_media(@kind)
      end
      alert(case @kind
      when :image then Language.text("Choose a JPEG or PNG photo.")
      when :video then Language.text("Choose an MP4 video.")
      else Language.text("Choose a supported, non-empty file with a short name.")
      end)
      nil
    end
  end
end

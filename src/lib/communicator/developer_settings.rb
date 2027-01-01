module Communicator
  class DeveloperSettings
    def initialize(host, context: nil, &current)
      @materials = SourceMaterials.new(host)
      @log, @context = host.hub.diagnostics, context
      @current = current
    end

    def fields
      save = Button.new(Language.text("Save module source code and instructions from the installer"))
      network = Button.new(@materials.windows_recipe? ? Language.text("Download source code for Telegram calls") :
        Language.text("Download available source code and supporting files for Telegram calls"))
      save.on(:press) { export(false) }
      network.on(:press) { export(true) }
      [save, network]
    end

    private

    def choose_directory
      get_file(Language.text("Choose a folder for the source archive"), path: EltenPath.with_separator(Dirs.documents), save: true)
    end

    def export_current?(context, phase, applied: nil)
      return true if @current.call
      @log.detail(:settings_export, :session_changed, context: context, phase: phase, applied: applied,
        location: caller_locations(1, 1).first)
      false
    end

    def export_notice(context, phase, message, applied: nil)
      alert(message)
    rescue StandardError => e
      # A failed announcement does not change the result of the file operation.
      @log.detail(:settings_export, :open_failed, context: context, phase: phase, notification: true,
        applied: applied, error: e, handled: true)
    end

    def export(network)
      context = @context
      phase = :before
      @log.detail(:settings_export, :start, context: context, trigger: :button, section: :developer,
        job: network ? :source_download : :save_file, destination: :file) { |operation| context = operation }
      return unless export_current?(context, phase)
      unless @materials.available?
        @log.detail(:settings_export, :unavailable, context: context, phase: phase)
        return export_notice(context, phase, Language.text("Source code is available after installation from a signed EGK package."))
      end
      directory = choose_directory
      return unless export_current?(context, phase)
      if directory.to_s.empty?
        @log.detail(:settings_export, :cancelled, context: context, phase: phase)
        return
      end
      if network
        phase = :check
        confirmed = confirm(prompt)
        return unless export_current?(context, phase)
        unless confirmed
          @log.detail(:settings_export, :declined, context: context, phase: phase)
          return
        end
        @log.detail(:settings_export, :confirmed, context: context, phase: phase)
      end
      phase = :execute
      path = if network
        DiagnosticTask.run(:source_download, context: context, title: Language.text("Downloading and verifying source code"), timeout: 900,
          cancellation_token: EltenAPI::Tasks::CancellationToken.new) do |_, token|
          @materials.download(directory, token)
        end
      else
        @log.with_context(context) { @materials.save_bridges(directory) }
      end
      phase = :finish
      return unless export_current?(context, phase, applied: !!path)
      @log.detail(:settings_export, path ? :ok : :save_failed, context: context, phase: phase, applied: !!path,
        reason: (:missing_result unless path))
      export_notice(context, phase, Language.text("Saved the file %{name}.") % { name: File.basename(path) }, applied: true) if path
    rescue EltenAPI::Tasks::Cancelled => e
      @log.detail(:settings_export, :cancelled, context: context, phase: phase, error: e, handled: true)
      nil
    rescue SourceMaterials::IntegrityError => e
      @log.detail(:settings_export, :unsafe, context: context, phase: phase, reason: :integrity, error: e, handled: true)
      return unless export_current?(context, phase)
      export_notice(context, phase, Language.text("The files do not match this build of EGK. The archive was not saved."))
    rescue EltenAPI::Tasks::TimedOut, Net::OpenTimeout, Net::ReadTimeout => e
      @log.detail(:settings_export, :timeout, context: context, phase: phase, error: e, handled: true)
      return unless export_current?(context, phase)
      export_notice(context, phase, Language.text("The source code download timed out. Try again."))
    rescue StandardError, LoadError => e
      result = e.is_a?(EltenAPI::Tasks::Busy) ? :busy : :save_failed
      @log.detail(:settings_export, result, context: context, phase: phase, error: e, handled: true)
      return unless export_current?(context, phase)
      export_notice(context, phase, network ? Language.text("Could not download or save the source code. Check your connection and the destination folder.") :
        Language.text("Could not save the source code. Choose another folder."))
    end

    def prompt
      services = if @materials.windows_recipe?
        Language.text("GitHub, FFmpeg, Xiph and the Go module server")
      elsif @materials.uses_xorg?
        Language.text("GitHub, FFmpeg, Xiph and X.Org")
      else
        Language.text("GitHub, FFmpeg and Xiph")
      end
      question = Language.text("Download approximately %{size} MB? The providers will see your IP address. The files will be saved without being run. The download sources are %{services}.") %
        { size: @materials.megabytes, services: services }
      return question if @materials.windows_recipe?
      question + " " + Language.text("These files alone are insufficient to rebuild the entire library.")
    end
  end
end

# frozen_string_literal: true

require "prism"

class DiagnosticVocabularyTest < Minitest::Test
  # Production deliberately ignores unknown data. Catch typos in code here,
  # without evaluating expressions or making the production filter permissive.
  class Check < Prism::Visitor
    Log = Communicator::Diagnostics
    Trace = Communicator::DiagnosticTrace
    NETWORKS = Communicator::TechnicalLog::NETWORKS
    TYPES = Trace::ENUMS.merge(stage: Log::STAGES, point: Trace::POINTS, result: Log::RESULTS, source: Log::SOURCES,
      network: NETWORKS + NETWORKS.map(&:to_sym), bridge_network: NETWORKS,
      notice_name: Trace::ENUMS.fetch(:notice_kind).map(&:to_s), count_name: Trace::COUNTS, duration_name: Trace::DURATIONS)
    FIELDS = Trace::ENUMS.keys + Trace::FLAGS + Trace::COUNTS + Trace::DURATIONS + Trace::RANGES.keys
    API = { detail: %i[point result], observe: %i[point], record: %i[stage result], track: %i[stage],
      action: %i[action], guard: %i[callback], bridge: %i[_ bridge_network] }.freeze
    OPTIONS = API.keys.to_h do |name|
      [name, Log.instance_method(name).parameters.filter_map { |kind, key| key if %i[key keyreq].include?(kind) }]
    end

    # First item is the target of **fields (or :local for wrappers that pass
    # only selected arguments). Subsequent items identify positional fields.
    # Qualify ambiguous names such as report, event or phase by their owner.
    WRAPPERS = {
      media_action: %i[action action], media_detail: %i[detail point result], media_phase: %i[observe point],
      media_stop: %i[detail _ point result], media_choice: %i[local _ point], media_download: %i[local kind],
      pause_voice: %i[local result], close_voice: %i[local result], stop_action: %i[local _ result],
      "MediaTrace.phase": %i[observe point], operate: %i[action action], video_result: %i[local result],
      trace_result: %i[detail result], recording_cleanup: %i[detail result], playback_control: %i[local audio_stage],
      audio_fault: %i[detail audio_stage result], call_problem: %i[local _ call_action result call_block],
      call_refused: %i[local _ result call_block], history_event: %i[detail result],
      "LiveSession.report": %i[detail point result], "Cleanup.report": %i[local result],
      worker_event: %i[detail _ ipc_stage result], "DiagnosticTask.event": %i[detail point result],
      "DiagnosticTask.run": %i[local job], "DiagnosticWorker.start": %i[local job],
      "DiagnosticWorker.event": %i[detail result phase worker_result], "MessageNotices.trace": %i[detail _ point result],
      "AuthenticationTrace.reject_start": %i[local _ _ result auth_issue],
      auth_event: %i[detail network auth_field point result], auth_flow: %i[local network auth_field],
      auth_input: %i[local network auth_field], auth_confirm: %i[local network auth_field], auth_secret: %i[local network auth_field],
      auth_current?: %i[local network auth_field], auth_dialog_error: %i[local network auth_field], skip_preview: %i[local reason],
      draft_event: %i[detail result], edit_detail: %i[detail result edit_op], write_profile_settings: %i[observe],
      watch_message: %i[local reason], stop_read_timer: %i[local reason result], blocked_selection: %i[local result surface trigger],
      trace_read_timer: %i[local _ reason result], refresh_read_timer: %i[local _ reason], blocked_read_timer: %i[local reason],
      log_visibility: %i[local visibility], confirm_action: %i[local _ _ point], skip_notice: %i[local _ _ reason],
      td_fallback: %i[local td_step], library_result: %i[local td_step result], sound_action: %i[local _ point],
      "ModuleSettings.watch": %i[local _ setting], "ModuleSettings.action_button": %i[local action],
      "ModuleSettings.finish": %i[local action],
      tick_phase: %i[local _ tick_step],
      "OAuthCallback.rejected_callback": %i[local callback_issue result],
      "LocalFile.issue": %i[detail file_step result reason],
      "ModuleSettings.confirm_change": %i[local reason], "ModuleSettings.log_page": %i[local trigger],
      "WhatsApp.upload": %i[local _ _ stage], "TelegramVoice.cleanup_media": %i[local _ stage],
      "Sounds.fallback": %i[detail], "View.dispatch": %i[local action], "Calls.call_action": %i[local _ call_action],
      "BridgeMessages.query": %i[local stage], "Messenger.query": %i[local stage], "WhatsApp.query": %i[local stage]
    }.freeze
    ALIASES = { auth_event: { issue: :auth_issue, source: :auth_source }, media_choice: { declined: :result },
      trace: { kind: :notice_name } }.freeze

    attr_reader :errors

    def initialize
      @errors = []
    end

    def scan(source, path)
      @path, @locals = path, {}
      tree = Prism.parse(source)
      raise "#{path}: #{tree.errors.first.message}" unless tree.success?
      visit(tree.value)
      @errors
    end

    def visit_class_node(node)
      previous, @owner = @owner, node.constant_path.name
      visit(node.body)
    ensure
      @owner = previous
    end
    alias visit_module_node visit_class_node

    def visit_def_node(node)
      previous, locals = @step, @locals
      @locals = {}
      @step = :step if node.parameters&.compact_child_nodes&.any? { |p| p.respond_to?(:name) && p.name == :step }
      super
    ensure
      @step, @locals = previous, locals
    end

    def visit_block_node(node)
      previous, locals = @step, @locals
      @locals = {}
      params = node.parameters
      if Prism::BlockParametersNode === params
        parameter = params.parameters&.requireds&.first
        @step = nil if parameter&.respond_to?(:name) && parameter.name == @step
        @step = parameter.name if node.equal?(@step_block) && Prism::RequiredParameterNode === parameter
      end
      super
    ensure
      @step, @locals = previous, locals
    end

    # Follow one local binding only. Do not execute calls or infer values
    # across methods, shadowed block parameters or multiple assignments.
    def visit_local_variable_write_node(node)
      super
      @locals[node.name] = @locals.key?(node.name) ? nil : node.value
    end

    def literal(node)
      return node unless Prism::LocalVariableReadNode === node && node.depth.zero?
      value = @locals[node.name]
      value if value && value.location.end_offset <= node.location.start_offset
    end

    def visit_call_node(node)
      previous = @step_block
      api, *positions = signature(node)
      if api
        args = node.arguments&.arguments || []
        positions.each_with_index { |key, index| check(key, literal(args[index])) unless key == :_ }
        fields(api, node.name, args.last) if Prism::KeywordHashNode === args.last
        @step_block = node.block if %i[action track observe].include?(api)
      end
      super
    ensure
      @step_block = previous
    end

    def signature(node)
      name, receiver = node.name, node.receiver
      if name == :new && receiver && %w[Failure Communicator::Failure].include?(receiver.slice)
        %i[local result]
      elsif API.key?(name)
        logger = receiver ? %i[log diagnostics @diagnostics @log @draft_log].include?(receiver.respond_to?(:name) && receiver.name) :
          %i[Diagnostics DiagnosticTrace DiagnosticSession].include?(@owner)
        return [name, *API[name]] if logger
      elsif name == :result= && Prism::LocalVariableReadNode === receiver && receiver.name == @step
        %i[local result]
      elsif name == :substep= && Prism::LocalVariableReadNode === receiver && receiver.name == :step
        %i[local substep]
      elsif %i[CallAudio VoiceStream].include?(@owner) && receiver && %i[new count disruption peak].include?(name)
        return %i[local _ point] if name == :new && %w[Counters CallAudio::Counters].include?(receiver.slice)
        if %w[@exchange @buffers].include?(receiver.slice)
          return %i[local count_name] if %i[count disruption].include?(name)
          return %i[local duration_name] if name == :peak
        end
      elsif name == :stage && @owner == :BridgePipe
        %i[local ipc_stage]
      elsif receiver.nil?
        WRAPPERS[name] || WRAPPERS[:"#{@owner}.#{name}"]
      elsif Prism::ConstantReadNode === receiver
        WRAPPERS[:"#{receiver.name}.#{name}"]
      elsif name == :trace_draft && %w[@input @edit field editor].include?(receiver.slice)
        %i[local]
      elsif name == :report && @owner == :LiveCalls && receiver.slice == "session"
        WRAPPERS[:"LiveSession.report"]
      end
    end

    def fields(api, name, hash)
      hash.elements.each do |pair|
        if Prism::AssocSplatNode === pair
          nested = literal(pair.value)
          fields(api, name, nested) if Prism::HashNode === nested && !nested.equal?(hash)
          next
        end
        if Prism::StringNode === pair.key
          reject(pair.key, "expected symbol key") unless api == :local
          next
        end
        next unless Prism::SymbolNode === pair.key
        key = pair.key.unescaped.to_sym
        next if name == :phase && key == :context
        if (mapped = ALIASES.dig(name, key))
          key = mapped
        elsif api == :local
          next unless %i[action trigger surface reason result].include?(key)
        elsif OPTIONS[api].include?(key)
          next unless key == :network || (api == :track && key == :source) || (api == :bridge && key == :result)
        elsif !%i[action detail observe bridge].include?(api) || !FIELDS.include?(key)
          reject(pair.key, "unknown field #{key}")
          next
        end
        check(key, literal(pair.value))
      end
    end

    def check(key, node)
      case node
      when Prism::IfNode, Prism::UnlessNode
        check(key, node.statements)
        check(key, node.is_a?(Prism::IfNode) ? node.subsequent : node.else_clause)
      when Prism::ElseNode then check(key, node.statements)
      when Prism::CaseNode
        node.conditions.each { |condition| check(key, condition.statements) }
        check(key, node.else_clause)
      when Prism::StatementsNode then check(key, node.body.last)
      when Prism::ParenthesesNode then check(key, node.body)
      when Prism::OrNode
        check(key, node.left)
        check(key, node.right)
      when Prism::AndNode then check(key, node.right)
      when Prism::SymbolNode, Prism::StringNode, Prism::IntegerNode, Prism::TrueNode, Prism::FalseNode
        value = case node
        when Prism::SymbolNode then node.unescaped.to_sym
        when Prism::StringNode then node.unescaped
        when Prism::IntegerNode then node.value
        else node.is_a?(Prism::TrueNode)
        end
        valid = TYPES.key?(key) ? TYPES[key].include?(value) : !Trace.fields(key => value).empty?
        reject(node, "#{key}=#{value.inspect}") unless valid
      end
    end

    def reject(node, explanation)
      @errors << "#{@path}:#{node.location.start_line}: #{explanation}"
    end
  end

  def test_application_uses_known_diagnostic_vocabulary
    root = File.expand_path("../src", __dir__)
    check = Check.new
    assert File.file?(File.join(root, "__app.rb"))
    Dir.glob("**/*.rb", base: root).each do |path|
      check.scan(File.read(File.join(root, path), encoding: "UTF-8"), path)
    end
    assert_empty check.errors, check.errors.join("\n")
  end

  def test_bridge_errors_and_translated_failures_are_distinguishable
    log = Communicator::Diagnostics
    [Communicator::BridgePipe, Communicator::MessengerPipe].each do |pipe|
      assert_empty pipe::ERRORS.values.uniq - log::RESULTS
    end
    source = "reason = online ? :invalid_code : :unknown_code\nraise Failure.new(reason)"
    assert_match(/result=:unknown_code/, Check.new.scan(source, "pairing.rb").join)
  end

  def test_valid_wrappers_and_unrelated_apis
    source = <<~RUBY
      log&.detail(:read_timer, active ? :start : :cancelled, reason: :move, context: nil)
      @hub.diagnostics.action(:read, trigger: :menu) { |step| step.result = :ok }
      @diagnostics.track(:history, source: :manual) { |entry| entry.result = :empty }
      media_action(:video, trigger: :enter, surface: :messages) { media_detail(:media_download, kind: :video) }
      MediaTrace.phase(:recording_encode, context: current, mono: true) { work }
      auth_event(network, :phone, :auth_input, :format, issue: :empty, source: :paste)
      DiagnosticTask.run(:request, title: title, timeout: 8)
      MessageNotices.trace(log, :notice_post, :ok, kind: "private")
      other.action(:unrelated, label: :title) { |step| step.result = :unrelated }
      log.action(:reply) { |item| other.each { |item| item.result = :unrelated } }
      log.action(:reply) { _1.result = :ok }
      player.record(:unrelated)
      watcher.observe(:unrelated)
      event(:unrelated)
      report(:unrelated)
      action(:unrelated)
    RUBY
    assert_empty Check.new.scan(source, "good.rb")
  end

  def test_rejected_constants_have_actionable_locations
    source = <<~RUBY
      log.detail(:bad_point, ready ? :ok : :bad_result)
      @log.record(:bad_stage, :ok)
      @log.track(:history, source: :bad_source) { |item| item.result = :bad_step }
      @hub.diagnostics.action(:bad_action, trigger: :bad_trigger)
      context&.log&.observe(:history_page, bad_key: dynamic)
      media_stop(step, :bad_media, :cancelled, **{reason: :bad_reason})
      auth_event(network, :bad_field, :auth_dialog, :format, issue: :bad_issue)
      @diagnostics.detail(:selection, trigger: "menu", focused: 1)
      options = {surface: :bad_surface}
      point = case kind; when :video then :bad_case; else :media_open; end
      log.detail(point, **options)
      @log.track(:history, network: :bad_network)
    RUBY
    assert_equal [
      "bad.rb:1: point=:bad_point", "bad.rb:1: result=:bad_result", "bad.rb:2: stage=:bad_stage",
      "bad.rb:3: source=:bad_source", "bad.rb:3: result=:bad_step", "bad.rb:4: action=:bad_action",
      "bad.rb:4: trigger=:bad_trigger", "bad.rb:5: unknown field bad_key", "bad.rb:6: point=:bad_media",
      "bad.rb:6: reason=:bad_reason", "bad.rb:7: auth_field=:bad_field", "bad.rb:7: auth_issue=:bad_issue",
      'bad.rb:8: trigger="menu"', "bad.rb:8: focused=1", "bad.rb:10: point=:bad_case", "bad.rb:9: surface=:bad_surface",
      "bad.rb:12: network=:bad_network"
    ], Check.new.scan(source, "bad.rb")
  end
end

module Communicator
  module FormChoices
    # ListBox preserves a surviving key, but silently picks a neighbour if
    # that key disappears. Do not let a pending Enter act on the neighbour.
    def replace_choices(list, state, rows)
      selected = state[:keys][list.index]
      state[:keys] = rows.keys
      list.update_options(rows.values, keys: state[:keys])
      state[:review] = true if selected && selected != state[:keys][list.index]
    end

    def selection_ready?(list, state)
      return false unless Communicator.foreground?
      return true unless state.delete(:review)
      list.focus(announce_header: false)
      false
    end

    def ambiguous_choice?(labels, index)
      selected = labels.fetch(index).gsub(/[[:space:]]+/, " ").strip
      selected.empty? || labels.each_with_index.any? do |label, position|
        position != index && label.gsub(/[[:space:]]+/, " ").strip.casecmp?(selected)
      end
    end

    def choose_index(options, header:, start_index: 0, back_label: Language.text("Back"))
      list = ListBox.new(options, header: header, index: start_index, quiet: true)
      list.extend(MessagePresentation)
      back = Button.new(back_label)
      form = Form.new([list, back], quiet: true)
      form.cancel_button = back
      selected = -1
      list.on(:select) do
        selected = list.index
        form.resume
      end
      back.on(:press) { form.resume }
      form.wait
      selected
    end
  end
end

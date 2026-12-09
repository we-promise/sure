# frozen_string_literal: true

module RuboCop
  module Cop
    module Sure
      # Flags code that sets the AI capsule's mark itself. Every model call runs in a job on an AI
      # queue, and ApplicationJob is what marks one; evals are the only code that calls a model from
      # the command line, through `outside`. Each way in is allowlisted to the files that need it
      # (Exclude for `outside`, AllowedWithinPaths for `within`), so a web thread can't quietly
      # mark itself inside. Ai::Capsule itself and test support are out of scope (Include/Exclude).
      #
      #   # bad
      #   Ai::Capsule.outside { transport.generate(request) }
      #   Ai::Capsule.within("ai_interactive") { generation.call }
      #   Ai::Capsule.enter
      #   Fiber[:ai_capsule] = :inside
      #
      #   # good (in app/models/eval/** or lib/tasks/evals.rake)
      #   Ai::Capsule.outside { Ai::Config.with(config) { generation.call } }
      #
      #   # good (in a job on an AI queue)
      #   generation.call
      class AiOutsideCapsule < Base
        MSG = "Only evals may call Ai::Capsule.outside; run AI calls in a job on an AI queue. " \
              "See docs/llm-guides/ai-pipeline.md."
        MARK_MSG = "Only ApplicationJob and Ai::Capsule set the AI capsule's mark; run AI calls in a " \
                   "job on an AI queue. See docs/llm-guides/ai-pipeline.md."

        MARKING_METHODS = %i[within enter leave mark].to_set.freeze

        def_node_matcher :capsule_call, <<~PATTERN
          ({send csend} (const (const {nil? cbase} :Ai) :Capsule) $_ ...)
        PATTERN

        def_node_matcher :capsule_storage_write?, <<~PATTERN
          ({send csend} (const {nil? cbase} :Fiber) :[]= (sym {:ai_capsule :ai_capsule_stack}) _)
        PATTERN

        def on_send(node)
          if capsule_storage_write?(node)
            add_offense(node, message: MARK_MSG)
          else
            case capsule_call(node)
            when :outside then add_offense(node)
            when *MARKING_METHODS then add_offense(node, message: MARK_MSG) unless allowed_within?(node)
            end
          end
        end
        alias on_csend on_send

        private
          def allowed_within?(node)
            capsule_call(node) == :within &&
              Array(cop_config["AllowedWithinPaths"]).any? { |pattern| File.fnmatch?(pattern, relative_path, File::FNM_PATHNAME) }
          end

          def relative_path
            path = processed_source.file_path.to_s
            root = config.base_dir_for_path_parameters.to_s
            path.start_with?("#{root}/") ? path.delete_prefix("#{root}/") : path
          end
      end
    end
  end
end

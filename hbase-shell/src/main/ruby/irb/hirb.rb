#
#
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements.  See the NOTICE file
# distributed with this work for additional information
# regarding copyright ownership.  The ASF licenses this file
# to you under the Apache License, Version 2.0 (the
# "License"); you may not use this file except in compliance
# with the License.  You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
require 'rbconfig'

module IRB
  WINDOZE = RbConfig::CONFIG['host_os'] =~ /mswin|mingw/

  # Subclass of IRB so can intercept methods
  class HIRB < Irb
    def self.command_names
      @command_names ||= ::Shell.commands.keys.map(&:to_sym).freeze
    end

    def initialize(workspace = nil, interactive = true, input_method = nil)
      # This is ugly.  Our 'help' method above provokes the following message
      # on irb construction: 'irb: warn: can't alias help from irb_help.'
      # Below, we reset the output so its pointed at /dev/null during irb
      # construction just so this message does not come out after we emit
      # the banner.  Other attempts at playing with the hash of methods
      # down in IRB didn't seem to work. I think the worst thing that can
      # happen is the shell exiting because of failed IRB construction with
      # no error (though we're not blanking STDERR)

      # Map the '/dev/null' according to the running platform
      # Under Windows platform the 'dev/null' is not fully compliant with unix,
      # and the 'NUL' object need to be use instead.
      devnull = '/dev/null'
      devnull = 'NUL' if WINDOZE
      f = File.open(devnull, 'w')
      $stdout = f
      # This is a workaround for the jruby issue 1372.
      # The stderr is an input to stty to re-adjust the terminal for the error('stdin isnt a terminal')
      # in case the command is piped with hbase shell(eg - >echo 'list' | bin/hbase shell)
      if $stdin.tty?
        `stty icrnl <&2`
      end
      @interactive = interactive
      # Errors must abort a script run to set the exit code, but not a live prompt
      @exit_on_error = !interactive || input_method.is_a?(::IRB::FileInputMethod)
      super(workspace, input_method)
      @context.extend(ContextHooks)
    ensure
      f.close
      $stdout = STDOUT
    end

    def set_context_workspace(workspace)
      if @context.respond_to?(:replace_workspace)
        # irb 1.13 and later keep a stack of workspaces
        @context.replace_workspace(workspace)
      elsif @context.respond_to?(:workspace=)
        @context.workspace = workspace
      else
        @context.instance_variable_set(:@workspace, workspace)
      end
    end

    # irb 1.0 takes no argument here, later versions take 'omit'
    def output_value(*)
      # Suppress output if last_value is 'nil'
      # Otherwise, when user types help, get ugly 'nil'
      # after all output.
      super unless @context.last_value.nil?
    end

    # IRB::Irb#eval_input calls this for any error raised by a statement. Overriding it, rather
    # than a copy of eval_input, keeps the shell working across irb versions.
    def handle_exception(exc)
      # HBASE-26741: Raise exception so Shell::exception_handler can catch it and set a proper
      # exit code on the process. Only a script run or -n needs that; a live prompt reports the
      # error and carries on (HBASE-30370).
      raise exc if @exit_on_error && !exc.is_a?(Interrupt)

      super
    end

    # HBASE-28660: Prevent command shadowing by incorrectly parsed local variables
    def reject_shadowing_locals
      cmd_names = self.class.command_names
      workspace_binding = @context.workspace.binding
      shadowing_vars = workspace_binding.local_variables & cmd_names
      return if shadowing_vars.empty?

      shadowing_vars.each do |var|
        warn "WARN: '#{var}' is a reserved HBase command. Local variable assignment ignored."
      end

      new_binding = @context.workspace.main.to_binding
      (workspace_binding.local_variables - shadowing_vars).each do |var|
        new_binding.local_variable_set(var, workspace_binding.local_variable_get(var))
      end
      set_context_workspace(::IRB::WorkSpace.new(new_binding))
    end

    # Added to the IRB::Context of an HIRB, so the checks run after every statement whichever
    # irb version drives the read-eval loop.
    module ContextHooks
      def evaluate(*args, **kwargs)
        super
      ensure
        irb.reject_shadowing_locals
      end
    end
  end

  ##
  # HBaseLoader serves a similar purpose to IRB::IrbLoader, but with a different separation of
  # concerns. This loader allows us to directly get the path for a filename in ruby's load path,
  # and then use that in IRB::Irb
  module HBaseLoader
    ##
    # Determine the loadable path for a given filename by searching through $LOAD_PATH
    #
    # Uses $LOAD_PATH.resolve_feature_path, which resolves files on disk as well as
    # entries inside jars on the classpath. Returns nil on miss.
    #
    # @param [String] filename
    # @return [String] path
    def self.path_for_load(filename)
      return File.absolute_path(filename) if File.exist? filename

      resolved = $LOAD_PATH.resolve_feature_path(filename)
      raise LoadError, "no such file to load -- #{filename}" if resolved.nil?

      _type, path = resolved
      path
    end

    ##
    # Return a file handle for the given file found in the load path
    #
    # @param [String] filename
    # @return [FileInputMethod] InputMethod for passing to IRB session
    def self.file_for_load(filename)
      FileInputMethod.new(File.new(path_for_load(filename)))
    end
  end
end

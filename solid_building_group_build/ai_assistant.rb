# frozen_string_literal: true
require 'json'
require 'fileutils'
require 'open3'
require 'tmpdir'

module SolidBuildingGroupBuild
  module AIAssistant
    extend self
    PROVIDERS = %w[auto codex claude gemini custom].freeze

    def config_path
      File.join(ENV.fetch('LOCALAPPDATA'), 'SBG SketchUp', 'ai_assistant.json')
    end

    def normalize(raw)
      raise ArgumentError, 'Invalid AI assistant settings.' unless raw.is_a?(Hash)
      provider = raw.fetch('provider', 'auto').to_s.strip.downcase
      path = raw.fetch('custom_path', '').to_s.strip
      raise ArgumentError, 'Choose Auto, Codex, Claude, Gemini or Custom.' unless PROVIDERS.include?(provider)
      raise ArgumentError, 'Invalid custom CLI path.' if path.size > 1024 || path.match?(/[\x00-\x1f"]/)
      raise ArgumentError, 'Enter the custom CLI executable path.' if provider == 'custom' && path.empty?
      {'provider'=>provider, 'custom_path'=>path}
    end

    def config
      File.file?(config_path) ? normalize(JSON.parse(File.read(config_path, encoding:'UTF-8'))) : normalize({})
    rescue JSON::ParserError, ArgumentError
      normalize({})
    end

    def save(raw)
      clean = normalize(raw)
      FileUtils.mkdir_p(File.dirname(config_path))
      temporary = config_path + '.tmp'
      File.write(temporary, JSON.pretty_generate(clean))
      File.rename(temporary, config_path)
      clean
    end

    def find_cli(name)
      candidates = ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).flat_map do |directory|
        directory = directory.sub(/\A"(.*)"\z/, '\\1')
        %w[.exe .cmd .bat].map { |extension| File.join(directory, name + extension) }
      end
      candidates += [File.join(Dir.home, '.local', 'bin', name+'.exe'),
                     File.join(ENV.fetch('APPDATA', File.join(Dir.home,'AppData','Roaming')), 'npm', name+'.cmd')]
      if name == 'codex'
        candidates = Dir.glob(File.join(Dir.home,'AppData','Local','OpenAI','Codex','bin','*','codex.exe')).sort_by { |p| File.mtime(p) }.reverse + candidates
      end
      candidates.find { |path| File.file?(path) }
    end

    def detected
      %w[codex claude gemini].to_h { |name| [name, find_cli(name)] }
    end

    def resolve(settings=config)
      clean = normalize(settings)
      found = detected
      provider = clean['provider']
      if provider == 'custom'
        path = clean['custom_path']
        raise 'Custom CLI executable was not found.' unless File.file?(path)
        return [provider, path]
      end
      provider = %w[codex claude gemini].find { |name| found[name] } if provider == 'auto'
      raise 'No supported AI CLI was found. Choose an installed assistant or a custom path.' unless provider && found[provider]
      [provider, found[provider]]
    end

    def info
      {'config'=>config, 'detected'=>detected}
    end

    def test(raw)
      settings = save(raw)
      provider, executable = resolve(settings)
      python = DrawingPacket.send(:find_python)
      raise 'The SBG Python runtime is unavailable.' unless python
      result = nil
      Dir.mktmpdir('sbg-ai-test-') do |directory|
        output = File.join(directory,'test.json')
        _out, _err, status = Open3.capture3(python,File.join(__dir__,'backend','ai_provider_cli.py'),
          '--test',executable,'--test-output',output)
        raise 'The CLI test did not return a result.' unless status.success? && File.file?(output)
        result = JSON.parse(File.read(output, encoding:'UTF-8'))
      end
      raise result.fetch('error', 'The CLI test failed.') unless result['ok']
      info.merge('message'=>"#{provider.capitalize} CLI found: #{result['version']}. Sign-in is checked when you run a review.")
    end
  end
end

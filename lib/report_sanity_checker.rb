require_relative "report_sanity_checker/version"
require_relative "report_sanity_checker/table"

require 'optparse'

class ReportSanityChecker
  # file and directories to check
  attr_accessor :patterns
  # print out column information for report
  attr_accessor :print_columns
  # print includes information for report
  attr_accessor :print_includes
  # run each report to ensure it works
  attr_accessor :run_it
  # print sql for each report
  attr_accessor :print_sql
  attr_accessor :limit
  attr_accessor :verbose
  # columns to show in column report (not currently used)
  # attr_accessor :columns

  #                 0      1       2     3      4     5      6
  HEADERS      = %w(column virtual sql   src    sort  hidden cond)
  HEADERS_SHOW =   [true,  true,   true, false, true, true,  true]

  def initialize
    @print_columns = true
    @print_includes = true
    @limit = 1000
  end

  def parse(args)
    options = OptionParser.new do |opts|
      opts.program_name = "report_sanity_checker"
      opts.version = "0.0.1"
      opts.banner = "Usage: [RAILS_ROOT=x] [PROFILE=true] report_sanity_checker [options] [directory|file]"
      opt(opts, self, ENV) do |o|
        o.opt(:run_it,         "--run", "Run report")
        o.opt(:print_sql,      "--sql", "Print report sql")
        o.opt(:print_columns,  "--[no-]columns", "Print column report (default: true)")
        o.opt(:print_includes, "--[no-]includes", "Print includes information (default: true)")
        o.opt(:limit,    "-l", "--limit INTEGER", "Limit the number of records returned")
        o.opt(:verbose,        "--verbose", "Verbose output")
        o.opt(nil,  "-h",      "--help", "Print this help") { |_| usage(opts) }
      end
    end

    options.parse!(args)

    ActiveRecord::Base.logger = Logger.new(STDOUT) if @verbose

    usage(options) if args.empty?
    @patterns = args
    self
  end

  def usage(options)
    puts options
    exit 1
  end

  def filenames
    return Dir["product/{views,reports}/**/*.{yaml,yml}"] if patterns.empty?

    patterns.flat_map do |pattern|
      if Dir.exist?(pattern)
        pattern = "#{pattern}/" unless pattern.ends_with?("/")
        Dir["#{pattern}**/*.{yaml,yml}"]
      elsif File.exist?(pattern)
        pattern
      else
        pattern_re = /#{pattern}/i
        Dir["product/{views,reports}/**/*.{yaml,yml}"].select { |f| f =~ pattern_re }
      end
    end
  end

  # Some report files are of a different form. convert them to a basic hash
  #
  # - MiqReport:
  #   title: Copy of Chargeback - Test SL
  #
  # TODO: run sanity for all reports in the file?
  def parse_file(filename)
    return filename if filename.kind_of?(MiqReport)
    data = YAML.load_file(filename)
    if data.kind_of?(Array) && data.size == 1 && data.first["MiqReport"]
      data = data.first["MiqReport"]
    end
    MiqReport.new(data)
  end

  # does the filename suggest a db value?
  # if it does not line up - then we will print to let people know
  def guess_class(filename)
    filename.split("/").last.split(".").first.split("-").first.gsub("_","::").split("__").first
  end

  def check_report(filename)
    rpt = parse_file(filename)

    if filename.kind_of?(MiqReport)
      # No header for MiqReport objects
    else
      name = filename
      name = "#{name} (#{rpt.db})" if rpt.db != guess_class(filename)

      # filename header (sometimes add in table name)
      puts "", "#{name}:"
    end

    begin
      rpt.db_class # ensure this print_columns be run

      # punting if we don't know the database class
      print_details(rpt)
      run_report(rpt)
    # NOTE: disabling this helps debug a number of issues
    rescue NameError
      puts "unknown class defined in ':db' field: #{rpt.db}"
    end
  rescue => e
    puts "error processing #{filename}"
    puts e.message
    puts e.backtrace
  end

  def self.run(argv = ARGV)
    checker = new.parse(argv)
    puts "running #{checker.filenames.size} reports"
    checker.filenames.each { |f| checker.check_report(f) }.size
  end

  def self.run_widgets

  end

  private

  ### CLI

  class OptSetter
    def initialize(opts, model, env)
      @opts  = opts
      @model = model
      @env   = env # not thrilled, but will do for now
    end

    def opt(attr_name, *args, &block)
      block ||= lambda { |v| @model.send("#{attr_name}=", v) } # default setter is name = value
      # populate with ENV vars
      if args[0] =~ /^ENV\[[:"']?([^'"]*)['"]\]/ && (value = @env[$1])
        args.shift
        block.call(value)
      end
      # show the default value
      if attr_name && attr_name !~ /^pass/ && @model.respond_to?(attr_name) && (value = @model.send(attr_name))
        args.last << " [#{value}]" # append default value to description
      end
      @opts.on(*args, &block)
    end
  end

  def opt(opts, model, env)
    yield OptSetter.new(opts, model, env)
  end

  # a, b, c

  def union_hash(primary, extras)
    return {} unless primary.present? && extras.present?
    primary.each_with_object({}) do |(n, v), h|
      if extras[n]
        h[n] = union_hash(v, extras[n])
      end
    end
  end

  def strs_to_fields(model, associations, cols)
    cols.map { |col| MiqExpression::Field.new(model, associations, col) }
  end

  # reports are typically in product/view/*.yml, this abbreviates that name, and padds to the left
  def short_padded_filename(filename, filenamesize)
    sf = filename.split("/")
    # shorten product/view/rpt.yml text - otherwise, just use the name
    sf = sf.size < 2 ? sf.last : "#{sf[1][0]}/#{sf[2..-1].join("/")}"
    if sf.size > filenamesize
      sf + "\n" + "".ljust(filenamesize)
    else
      sf.ljust(filenamesize)
    end
  end

  def print_details(rpt)
    #
    # includes columns
    # comprised of (include || invent_report_include) + include_for_find
    # We pass tags to scope.includes()

    # need to call before rpt.cols (since that will auto derive it)
    cols_available = !rpt.cols_available?

    # fields used for find (mostly reports) - format: ActiveRecord hash
    include_for_find = rpt.include_for_find

    includes_available = rpt.include.present?
    # declared includes format: ar hash
    includes_declared  = rpt.include_as_hash # aka rpt.include_as_hash(rpt.include)
    # invented includes from col_order and sortby format: AR hash
    includes_generated = rpt.invent_includes
    # final includes used by the report AR hash => include_for_find + (includes || includes_generated)
    full_includes_tbls = rpt.get_include_for_find
    # full_includes without include_for_find merged in
    # includes_available ? includes_declared : includes_generated
    includes_tbls = rpt.get_include

    # includes, conditional, and display filter columns format: Array[model.column]
    includes_cols = rpt.includes_columns
    cond_cols = rpt.condition_columns
    display_cols = rpt.display_filter_columns

    # --
    klass = rpt.db_class

    # Create a table to display the columns
    tbl = Table.new
    visible_headers = HEADERS.each_with_index.select { |_, i| HEADERS_SHOW[i] }.map(&:first)
    tbl.headings = visible_headers

    # Add columns to the table
    print_cols_to_table(tbl, rpt, rpt.col_order, "hidden", includes_cols, cond_cols, display_cols)

    # temp variable representing the columns in the report from the primary model (not virtual attributes)
    # In most cases, rpt_cols + includes_cols == col_order.
    # If cols is not in the report, it is derived from from col_order
    # Would like to drop this field and enhance virtual_attributes to bring back everything necessary.
    # Still needed for some ui logic
    rpt_cols = Set.new(rpt.cols)

    # cols brought back in sql but not displayed
    # they may be used by custom ui logic or a ruby virtual attribute
    # typically cols not needed and can be removed. [Find a way to get this logic into uses or virtual_attributes]
    sql_only = rpt_cols - rpt.col_order
    print_cols_to_table(tbl, rpt, sql_only, "sql only", includes_cols, cond_cols, display_cols)

    # cols brought back via includes, but not displayed
    # the field may be used by custom ui logic or a ruby virtual attribute
    # do note, this was based upon the assumption that all includes could be derived from column names
    # this was rolled back - so this may not be completely relevant
    include_only = includes_cols - rpt.col_order
    print_cols_to_table(tbl, rpt, include_only, "include", includes_cols, cond_cols, display_cols)

    # cols in sort but not displayed
    sort_only = Set.new(Array.wrap(rpt.sortby)) - rpt.col_order - includes_cols - rpt_cols
    print_cols_to_table(tbl, rpt, sort_only, "sort only", includes_cols, cond_cols, display_cols)

    # cols in condition but not displayed
    cond_only = cond_cols - rpt.col_order - includes_cols - rpt_cols
    print_cols_to_table(tbl, rpt, cond_only, "cond only", includes_cols, cond_cols, display_cols)

    tbl.print_all if print_columns

    # would like suggestion to drop cols, but no way to know if it was generated or specified in report.yaml
    if cols_available
      if sql_only.empty?
        puts "unneeded 'cols:' block"
      elsif !print_columns
        puts "extra cols in cols block: #{sql_only}"
      end
    end

    # they declared include_for_find, but includes already contained all the includes - so it was unnecessary
    if include_for_find && (full_includes_tbls == includes_tbls)
      # there was an include_for_find, yet it didn't modify anything in includes
      puts "unneeded 'include_for_find:' block"
    end

    # see https://github.com/ManageIQ/manageiq/pull/13675
    # see last message of https://github.com/ManageIQ/manageiq/pull/13675 (include changes were reverted)

    # may want to print out problems even if print_includes is missing
    if includes_available
      # include_for_find can make up for missing entries in includes_declared - merging it
      # TODO: remove custom logic here for get_includes vs generated
      # TODO: also compare include_for_find vs generated
      declared_v_generated_includes = includes_generated.deep_merge(include_for_find || {})
      if includes_generated == includes_declared
        puts "unneeded 'includes:' block"
        if include_for_find && (full_includes_tbls != includes_tbls)
          # already declared up top if it is not needed.
          # but if the include is not needed, but we need include_for_find, lets highlight that
          puts "NEED 'include_for_find:' block"
        end
        if print_includes
          puts "", "includes", "========="
          puts "includes declared: #{includes_declared}"
          puts "include_for_find: #{include_for_find}" if include_for_find
        end
      elsif declared_v_generated_includes == includes_declared
        # did include_for_find add anything useful?
        puts ""
      elsif print_includes
        puts "", "includes", "========="
        puts "includes declared: #{includes_declared}"
        puts "includes generated: #{includes_generated}"
      end
      # these are not needed for the query (may be needed for the screen or ruby attributes)
      # generator includes this
      puts "", "extra includes: #{include_for_find.inspect}" if include_for_find.present?
    elsif rpt.include
      puts "", "unneeded includes block (was empty)"
    # elsif print_includes
    #   # not sure if we want to print this, or be non-verbose (so we can scan a bunch of them)
    #   puts "", "no includes block defined"
    #   puts "includes generated: #{includes_generated}"
    end

    # fields used for scope.references(). doesn't have tags
    # puts "references: #{rpt.get_include}"

    # if the include_for_find matches what we will generate, no need to specify
    unneeded_iff = union_hash(includes_tbls, include_for_find)
    puts "", "unneeded includes_for_find: #{unneeded_iff.inspect}" if unneeded_iff.present?

    if full_includes_tbls&.present? && full_includes_tbls != includes_tbls
      puts "", "includes: #{full_includes_tbls}" if print_includes
      puts "", "includes validity", "================", ""
      trace_includes(klass, full_includes_tbls)
    end
  # NOTE: remove when debugging this code
  rescue NameError => e
    puts "not able to fetch class: #{e.message}"
  end

  def run_report(rpt, options = {:limit => @limit})
    return unless print_sql || run_it

    # code based upon MiqReport::Generator#generate_table
    # rpt.generate_table(:user => User.super_admin)
    User.with_user(User.super_admin) do
      # run it implies printing the sql
      if run_it
        if ENV["PROFILE"].to_s !~ /true/i
          rslt, counts = _timed_generate_table(rpt, options, )
        else
          puts bookend(rpt.name, gc: true) do
            rslt, counts = _timed_generate_table(rpt, options)
          end
        end
        fmt_all   = Time.at(counts[:all]).utc.strftime("%H:%M:%S") # %U for ms
        fmt_table = Time.at(counts[:table]).utc.strftime("%H:%M:%S")
        fmt_fetch = Time.at(counts[:fetch]).utc.strftime("%H:%M:%S")
        puts "", "report ran with #{counts[:count]} rows in #{fmt_all}s. table: #{fmt_table}s, fetch: #{fmt_fetch}s"
      elsif print_sql
        rslt, _ = _timed_generate_table(rpt, options, print_sql: true)
      end
    end
  rescue => e
    puts "", "could not run report", e.message
    puts e.backtrace
  end

  # extracted from MiqReport::Generator#_generate_table
  def generate_table_method(rpt)
    if rpt.db == rpt.class.name # Build table based on data from passed in report object
      ["table_from_report", nil] # "build_table_from_report"
    elsif rpt.send(:custom_results_method)
      ["custom_method", "generate_custom_method_results"]
    elsif rpt.performance
      ["performance", "generate_performance_results"]
    elsif rpt.send(:interval) == 'daily' && rpt.send(:db_klass) <= MetricRollup
      ["daily rollup", "generate_daily_metric_rollup_results"]
    elsif rpt.send(:interval)
      ["interval rollup", "generate_interval_metric_results"]
    else
      ["basic", "generate_basic_results"]
    end
  end

  def _timed_generate_table(rpt, options, run_it: false, print_sql: false)
    start_time = current_time
    rslt       = _generate_table(rpt, options)
    puts_table_sql(rslt) if print_sql
    fetch_time = current_time

    count      = rslt.to_a.size
    end_time   = current_time

    counts = {
      :count => count,
      :all   => end_time - start_time,
      :table => fetch_time - start_time,
      :fetch => end_time - fetch_time
    }

    [rslt, counts]
  end

  # copy of MiqReport::Generator#_generate_table
  def _generate_table(rpt, options = {})
    pretty_name, method_name = generate_table_method(rpt)
    #return build_table_from_report(rpt, options) if rpt.db == rpt.class.name # Build table based on data from passed in report object
    raise "#{pretty_name} not supported in sanity checker yet" if method_name.nil?
    rpt.send(:_generate_table_prep)

    puts "", "generate_table (via #{pretty_name})"
    rpt.send(method_name, options)
  end

  def puts_table_sql(rslt)
    if rslt.respond_to?(:to_sql)
      puts "sql", rslt.to_sql rescue "sql issues"
    else
      puts "sql not supported by #{rslt.class.name}#{" (#{rslt.size}) rows" if rslt.kind_of?(Array)}"
    end
  end

  def current_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def print_cols_to_table(table, rpt, cols, desc, includes_cols, cond_cols, display_cols)
    klass = rpt.db_class
    rpt_cols = Set.new(rpt.cols)
    col_order = rpt.col_order
    sort_cols = Set.new(Array.wrap(rpt.sortby))

    cols.each do |col|
      in_rpt  = rpt_cols.include?(col)
      in_inc  = includes_cols.include?(col)
      in_col  = col_order.include?(col) ? ""     : desc # true
      in_sort = sort_cols.include?(col)     ? "sort" : ""
      in_miq  = [cond_cols.include?(col) ? "cond" : nil, display_cols.include?(col) ? "display" : nil].compact.join(" ")

      # Process column information
      *class_names, col_name = [klass&.name || "unknown"] + col.split(".")
      field_name = "#{class_names.join(".")}-#{col_name.downcase}"

      f = MiqExpression.parse_field_or_tag(field_name)
      col_src = in_rpt ? (in_inc ? "both" : "col") : (in_inc ? "includes" : "missing")

      STDERR.puts "problem houston: column #{col} should contain only lowercase letters" if col.match?(/[A-Z]/)
      STDERR.puts "problem houston: #{klass}...#{col} (#{field_name})" if f.nil?

      # Determine virtual attribute type
      va =
        if f.kind_of?(MiqExpression::Tag) # => f.tag?
          "tag"
        elsif f.virtual_reflection?
          "join"
        elsif f.virtual_attribute?
          "attr"
        elsif klass.nil?
          "unknown.k"
        elsif f.try(:db_column?)
          # these are both good - no reason to call them out
          "" # f.associations.present? ? "join" : "db"
        else
          "unknown"
        end

      # Determine SQL support
      # TODO: add MiqExpression::Tag#attribute_supported_by_sql?
      sql_support = klass ? f.try(:attribute_supported_by_sql?) ? "sql" : "ruby" : "?"

      # Create row values and add to table
      values = [col, va, sql_support, col_src, in_sort, in_col, in_miq]
      visible_values = values.each_with_index.select { |_, i| HEADERS_SHOW[i] }.map(&:first)
      table << visible_values
    end
  end

  def trace_includes(klass, includes)
    klass_reflections = klass.reflections
    includes.each do |k, v|
      if relation = klass_reflections[k.to_s]
        if relation.options[:polymorphic]
          puts "poly ref: #{klass.name}.#{k}"
        else
          puts "relation: #{klass.name}.#{k}"
          trace_includes(relation.klass, v)
        end
      elsif klass.virtual_attribute?(k)
        puts "virt att: #{klass.name}.#{k}"
      elsif klass.virtual_reflection?(k)
        puts "virt ref: #{klass.name}.#{k}"
      else
        puts "unknown:  #{klass.name}.#{k}"
      end
    end
  end
end

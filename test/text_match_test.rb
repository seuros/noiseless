# frozen_string_literal: true

require "test_helper"

class TextMatchTest < PostgresqlSearchCase
  def setup
    super
    Noiseless::TextMatch.reset_capabilities!
    @miauwer = create_article(title: "Marissa Miäuwer Exportberatung", author: "Marissa.Miauwer@mail.example.com")
    @percent = create_article(title: "Quxqux 100% Organic", author: "REF_2041")
  end

  def teardown
    Noiseless::TextMatch.reset_capabilities!
    super
  end

  test "folded and fuzzy match regardless of case and accents" do
    %i[folded fuzzy].each do |mode|
      %w[miauwer MIÄUWER marissa EXPORTBERATUNG].each do |query|
        assert_includes match(query, :title, mode:), @miauwer, "#{mode}: #{query}"
      end
    end
  end

  test "fuzzy tolerates a misspelling, folded does not" do
    assert_includes match("Marissa Miawer Exportberatung", :title), @miauwer
    assert_not_includes match("Marissa Miawer Exportberatung", :title, mode: :folded), @miauwer
  end

  test "contains matches substrings regardless of case" do
    assert_equal [@miauwer], match("marissa.miauwer@mail", :author, mode: :contains)
    assert_equal [@percent], match("ref_2041", :author, mode: :contains)
  end

  test "contains does not fuzz" do
    assert_empty match("REF_2014", :author, mode: :contains)
  end

  test "like wildcards in the query are literal" do
    assert_equal [@percent], match("100%", :title, mode: :contains)
    assert_empty match("%", :author, mode: :contains)
    assert_empty match("REF_2_41", :author, mode: :contains)
  end

  test "composes with the caller's relation" do
    scope = Article.where(status: "archived")
    assert_empty Noiseless::TextMatch.apply(scope, "miauwer", fuzzy: :title)
  end

  test "matches any of several fields" do
    assert_includes match("MIAUWER@", :title, :author), @miauwer
  end

  test "accepts table- and schema-qualified fields" do
    assert_includes match("miauwer", "articles.title"), @miauwer
    assert_includes match("miauwer", "public.articles.title"), @miauwer
  end

  test "casts non-text columns to text" do
    assert_includes match(@miauwer.id.to_s, :id, mode: :contains), @miauwer
  end

  test "a blank query leaves the relation untouched" do
    scope = Article.where(status: "published")
    assert_equal scope.to_sql, Noiseless::TextMatch.apply(scope, "  ", fuzzy: :title).to_sql
  end

  test "mixes field kinds" do
    assert_equal [@percent], Noiseless::TextMatch.apply(Article.all, "ref_2041", folded: :title, contains: :author).to_a
    assert_equal [@miauwer], Noiseless::TextMatch.apply(Article.all, "miäuwer", folded: :title, contains: :author).to_a
  end

  test "rejects unknown qualified columns and tables, even for a blank query" do
    assert_raises(ArgumentError) { match("", "articles.nope") }
    assert_raises(ArgumentError) { match("", "nope.title") }
    assert_raises(ArgumentError) { Noiseless::TextMatch.apply(Article.all, "x") }
    assert_raises(ArgumentError) { Noiseless::TextMatch.apply(Article.all, "x", regex: :title) }
  end

  test "uses the immutable unaccent wrapper when the database defines it" do
    assert_not_includes Noiseless::TextMatch.apply(Article.all, "miauwer", fuzzy: :title).to_sql, "noiseless_unaccent("

    ActiveRecord::Base.connection.execute(Noiseless::TextMatch::UNACCENT_FUNCTION_SQL)
    Noiseless::TextMatch.reset_capabilities!

    assert_includes Noiseless::TextMatch.apply(Article.all, "miauwer", fuzzy: :title).to_sql, "noiseless_unaccent("
    assert_includes match("miauwer", :title), @miauwer
  end

  test "falls back to plain ILIKE without the extensions" do
    bare = Noiseless::TextMatch::Capabilities.new(trgm: false, unaccent: false, unaccent_function: false)
    Noiseless::TextMatch.stub(:capabilities, bare) do
      sql = Noiseless::TextMatch.apply(Article.all, "marissa", fuzzy: :title).to_sql
      assert_not_includes sql, "unaccent("
      assert_not_includes sql, " % "
      assert_includes match("MARISSA", :title), @miauwer
    end
  end

  private

  def match(query, *fields, mode: :fuzzy)
    Noiseless::TextMatch.apply(Article.all, query, mode => fields).to_a
  end

  def create_article(**attributes)
    Article.create!(content: "text match fixture", **attributes)
  end
end

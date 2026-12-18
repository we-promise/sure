require "test_helper"

class VectorStore::PgvectorTest < ActiveSupport::TestCase
  setup do
    @adapter = VectorStore::Pgvector.new
    # Schema provisioning is exercised by its own tests below; the operation
    # tests stub it out so their mock connections only see the op's SQL.
    @adapter.stubs(:ensure_schema!)
    @adapter.stubs(:quoted).with { true }.returns(TABLE)
    VectorStore::Pgvector.stubs(:tables).returns([ TABLE ])
  end

  TABLE = "vector_store_chunks_3".freeze

  test "a document's chunks go to the table for the size its vectors have, whatever the model declares" do
    @adapter.stubs(:extract_text).returns("rent")
    @adapter.stubs(:chunk_text).returns([ "rent" ])
    Ai::Embeddings.stubs(:index).returns([ [ 0.1, 0.2, 0.3 ] ])
    @adapter.expects(:ensure_schema!).with("vector_store_chunks_3", 3)
    conn = mock("connection")
    conn.stubs(:transaction).yields
    conn.expects(:exec_insert).with(regexp_matches(/INSERT INTO vector_store_chunks_3/), anything, anything)
    @adapter.stubs(:connection).returns(conn)

    assert @adapter.upload_file(store_id: "store-123", file_content: "rent", filename: "a.txt").success?
  end

  test "embeddings of more than one size are refused, naming the sizes" do
    @adapter.stubs(:extract_text).returns("a\n\nb")
    @adapter.stubs(:chunk_text).returns([ "a", "b" ])
    Ai::Embeddings.stubs(:index).returns([ [ 0.1, 0.2, 0.3 ], [ 0.1, 0.2 ] ])

    response = @adapter.upload_file(store_id: "store-123", file_content: "a", filename: "a.txt")

    assert_not response.success?
    assert_includes response.error.message, "more than one size: 3, 2"
  end

  test "create_store returns a UUID" do
    response = @adapter.create_store(name: "Test Store")
    assert response.success?
    assert_match(/\A[0-9a-f-]{36}\z/, response.data[:id])
  end

  test "delete_store executes delete query" do
    mock_conn = mock("connection")
    mock_conn.expects(:exec_delete).with(
      "DELETE FROM #{TABLE} WHERE store_id = $1",
      "VectorStore::Pgvector DeleteStore",
      anything
    ).returns(0)

    @adapter.stubs(:connection).returns(mock_conn)

    response = @adapter.delete_store(store_id: "store-123")
    assert response.success?
  end

  test "upload_file extracts text, chunks, embeds, and inserts" do
    file_content = "Hello world"
    filename = "test.txt"
    store_id = "store-123"

    @adapter.expects(:extract_text).with(file_content, filename).returns("Hello world")
    @adapter.expects(:chunk_text).with("Hello world").returns([ "Hello world" ])
    family = families(:dylan_family)
    Ai::Embeddings.expects(:index).with([ "Hello world" ], family:).returns([ [ 0.1, 0.2, 0.3 ] ])

    mock_conn = mock("connection")
    mock_conn.expects(:transaction).yields
    mock_conn.expects(:exec_insert).once
    @adapter.stubs(:connection).returns(mock_conn)

    response = @adapter.upload_file(store_id: store_id, file_content: file_content, filename: filename, family:)
    assert response.success?
    assert_match(/\A[0-9a-f-]{36}\z/, response.data[:file_id])
    assert_equal "ready", response.data[:status]
  end

  test "upload_file fails when text extraction returns nil" do
    @adapter.expects(:extract_text).returns(nil)

    response = @adapter.upload_file(store_id: "store-123", file_content: "\x00binary", filename: "photo.png")
    assert_not response.success?
    assert_match(/Could not extract text/, response.error.message)
  end

  test "upload_file fails when no chunks produced" do
    @adapter.expects(:extract_text).returns("some text")
    @adapter.expects(:chunk_text).returns([])

    response = @adapter.upload_file(store_id: "store-123", file_content: "some text", filename: "empty.txt")
    assert_not response.success?
    assert_match(/No chunks produced/, response.error.message)
  end

  test "upload_file inserts multiple chunks in a transaction" do
    @adapter.expects(:extract_text).returns("chunk1\n\nchunk2")
    @adapter.expects(:chunk_text).returns([ "chunk1", "chunk2" ])
    Ai::Embeddings.expects(:index).returns([ [ 0.1, 0.1, 0.1 ], [ 0.2, 0.2, 0.2 ] ])

    mock_conn = mock("connection")
    mock_conn.expects(:transaction).yields
    mock_conn.expects(:exec_insert).twice
    @adapter.stubs(:connection).returns(mock_conn)

    response = @adapter.upload_file(store_id: "store-123", file_content: "chunk1\n\nchunk2", filename: "doc.txt")
    assert response.success?
  end

  test "remove_file executes delete with store_id and file_id" do
    mock_conn = mock("connection")
    mock_conn.expects(:exec_delete).with(
      "DELETE FROM #{TABLE} WHERE store_id = $1 AND file_id = $2",
      "VectorStore::Pgvector RemoveFile",
      anything
    ).returns(1)

    @adapter.stubs(:connection).returns(mock_conn)

    response = @adapter.remove_file(store_id: "store-123", file_id: "file-456")
    assert response.success?
  end

  test "search embeds query and returns scored results" do
    query_vector = [ 0.1, 0.2, 0.3 ]
    family = families(:dylan_family)
    Ai::Embeddings.expects(:query).with("income", family:, user: nil).returns(query_vector)

    mock_result = [
      { "content" => "Total income: $85,000", "filename" => "tax_return.pdf", "file_id" => "file-xyz", "score" => 0.95 }
    ]

    mock_conn = mock("connection")
    mock_conn.stubs(:table_exists?).returns(true)
    mock_conn.expects(:exec_query).returns(mock_result)
    @adapter.stubs(:connection).returns(mock_conn)

    response = @adapter.search(store_id: "store-123", query: "income", max_results: 5, family:)
    assert response.success?
    assert_equal 1, response.data.size
    assert_equal "Total income: $85,000", response.data.first[:content]
    assert_equal "tax_return.pdf", response.data.first[:filename]
    assert_equal 0.95, response.data.first[:score]
    assert_equal "file-xyz", response.data.first[:file_id]
  end

  test "search drops chunks under the embedding model's threshold" do
    Ai::Embeddings.stubs(:query).returns([ 0.1, 0.2, 0.3 ])
    mock_conn = mock("connection")
    mock_conn.stubs(:table_exists?).returns(true)
    mock_conn.expects(:exec_query).returns([ { "content" => "rent", "filename" => "a.pdf", "file_id" => "f1", "score" => 0.84 },
                                             { "content" => "payroll", "filename" => "b.pdf", "file_id" => "f2", "score" => 0.14 } ])
    @adapter.stubs(:connection).returns(mock_conn)

    response = @adapter.search(store_id: "store-123", query: "monthly rent")

    assert_equal [ "rent" ], response.data.map { _1[:content] }
  end

  test "an embedding the route can't make fails the search, not the caller" do
    unavailable = Ai::Error::Unavailable.new(:not_configured)
    Ai::Embeddings.expects(:query).raises(unavailable)

    response = @adapter.search(store_id: "store-123", query: "rent")

    assert_not response.success?
    assert_includes response.error.message, unavailable.message
  end

  test "a query of a size nothing was indexed at finds nothing" do
    Ai::Embeddings.expects(:query).returns([ 0.1, 0.2, 0.3, 0.4 ])
    @adapter.stubs(:connection).returns(mock("connection").tap { _1.expects(:table_exists?).with("vector_store_chunks_4").returns(false) })

    response = @adapter.search(store_id: "store-123", query: "rent")

    assert response.success?
    assert_empty response.data
  end

  test "search returns empty array when no results" do
    Ai::Embeddings.expects(:query).returns([ 0.1, 0.2, 0.3 ])

    mock_conn = mock("connection")
    mock_conn.stubs(:table_exists?).returns(true)
    mock_conn.expects(:exec_query).returns([])
    @adapter.stubs(:connection).returns(mock_conn)

    response = @adapter.search(store_id: "store-123", query: "nothing")
    assert response.success?
    assert_empty response.data
  end

  test "wraps errors in failure response" do
    @adapter.expects(:extract_text).raises(StandardError, "unexpected error")

    response = @adapter.upload_file(store_id: "store-123", file_content: "data", filename: "test.txt")
    assert_not response.success?
    assert_equal "unexpected error", response.error.message
  end

  test "supported_extensions matches extractable formats only" do
    assert_includes @adapter.supported_extensions, ".pdf"
    assert_includes @adapter.supported_extensions, ".txt"
    assert_includes @adapter.supported_extensions, ".csv"
    assert_not_includes @adapter.supported_extensions, ".png"
    assert_not_includes @adapter.supported_extensions, ".zip"
    assert_not_includes @adapter.supported_extensions, ".docx"
  end

  test "ensure_schema! is a no-op when the table already exists" do
    adapter = VectorStore::Pgvector.new

    mock_conn = mock("connection")
    mock_conn.expects(:table_exists?).with(TABLE).returns(true)
    mock_conn.expects(:create_table).never
    adapter.stubs(:connection).returns(mock_conn)

    adapter.send(:ensure_schema!, TABLE, 3)
    # Memoized: a second call must not hit the connection again.
    adapter.send(:ensure_schema!, TABLE, 3)
  end

  test "ensure_schema! provisions extension, table, and indexes when missing" do
    adapter = VectorStore::Pgvector.new

    mock_conn = mock("connection")
    mock_conn.expects(:table_exists?).with(TABLE).returns(false)
    mock_conn.expects(:extension_enabled?).with("vector").returns(false)
    mock_conn.expects(:enable_extension).with("vector")
    mock_conn.expects(:create_table).with(TABLE, id: :uuid, if_not_exists: true)
    mock_conn.expects(:add_index).times(3)
    adapter.stubs(:connection).returns(mock_conn)

    adapter.send(:ensure_schema!, TABLE, 3)
  end

  test "ensure_schema! wraps provisioning failures in VectorStore::Error" do
    adapter = VectorStore::Pgvector.new

    mock_conn = mock("connection")
    mock_conn.expects(:table_exists?).returns(false)
    mock_conn.expects(:extension_enabled?).raises(ActiveRecord::StatementInvalid.new("permission denied"))
    adapter.stubs(:connection).returns(mock_conn)

    error = assert_raises(VectorStore::Error) { adapter.send(:ensure_schema!, TABLE, 3) }
    assert_match(/pgvector store unavailable/, error.message)
  end

  test "available? is true when a chunks table exists" do
    VectorStore::Pgvector.unstub(:tables)
    conn = mock("connection")
    conn.expects(:tables).returns([ "vector_store_chunks_384" ])
    ActiveRecord::Base.stubs(:connection).returns(conn)

    assert VectorStore::Pgvector.available?
  end

  test "available? is true when the extension is available but the table is missing" do
    VectorStore::Pgvector.unstub(:tables)
    conn = mock("connection")
    conn.expects(:tables).returns([])
    conn.expects(:select_value).returns(1)
    ActiveRecord::Base.stubs(:connection).returns(conn)

    assert VectorStore::Pgvector.available?
  end

  test "available? is false when neither table nor extension is available" do
    VectorStore::Pgvector.unstub(:tables)
    conn = mock("connection")
    conn.expects(:tables).returns([])
    conn.expects(:select_value).returns(nil)
    ActiveRecord::Base.stubs(:connection).returns(conn)

    assert_not VectorStore::Pgvector.available?
  end
end

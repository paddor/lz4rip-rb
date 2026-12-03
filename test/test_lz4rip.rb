# frozen_string_literal: true

require_relative "test_helper"
require "objspace"

describe Lz4rip do
  it "version is a non empty string" do
    assert_instance_of String, Lz4rip::VERSION
    refute_empty Lz4rip::VERSION
  end
end


describe Lz4rip::FrameCodec, "without a dictionary" do
  before do
    @codec = Lz4rip::FrameCodec.new
  end


  it "round trips empty string" do
    ct = @codec.compress("")
    assert_equal "", @codec.decompress(ct)
  end


  it "round trips single byte" do
    ct = @codec.compress("x")
    assert_equal "x", @codec.decompress(ct)
  end


  it "round trips ascii text" do
    pt = "the quick brown fox jumps over the lazy dog"
    assert_equal pt, @codec.decompress(@codec.compress(pt))
  end


  it "round trips repetitive input and compresses" do
    pt = "A" * 100_000
    ct = @codec.compress(pt)
    assert_operator ct.bytesize, :<, pt.bytesize / 10
    assert_equal pt, @codec.decompress(ct)
  end


  it "round trips random bytes 1mib" do
    pt = Random.bytes(1_048_576)
    assert_equal pt, @codec.decompress(@codec.compress(pt))
  end


  it "round trips binary data with nul bytes" do
    pt = (0..255).map(&:chr).join * 16
    pt.force_encoding(Encoding::ASCII_8BIT)
    assert_equal pt, @codec.decompress(@codec.compress(pt))
  end


  it "emits lz4 frame magic" do
    ct = @codec.compress("anything")
    assert_equal [0x04, 0x22, 0x4D, 0x18], ct.bytes.first(4)
  end


  it "compress returns binary encoding" do
    ct = @codec.compress("hello")
    assert_equal Encoding::ASCII_8BIT, ct.encoding
  end


  it "decompress returns binary encoding" do
    pt = @codec.decompress(@codec.compress("hello"))
    assert_equal Encoding::ASCII_8BIT, pt.encoding
  end


  it "decompress allows exact max decompressed size" do
    pt = "frame limit payload " * 100
    ct = @codec.compress(pt)

    assert_equal pt, @codec.decompress(ct, max_decompressed_size: pt.bytesize)
  end


  it "decompress rejects over max decompressed size" do
    pt = "frame limit payload " * 100
    ct = @codec.compress(pt)

    err = assert_raises(Lz4rip::DecompressError) do
      @codec.decompress(ct, max_decompressed_size: pt.bytesize - 1)
    end
    assert_match(/decompressed size limit exceeded/, err.message)
  end


  it "decompress limit applies to concatenated frames" do
    first = "A" * 1_000
    second = "B" * 1_000
    ct = @codec.compress(first) + @codec.compress(second)

    assert_equal first + second,
      @codec.decompress(ct, max_decompressed_size: first.bytesize + second.bytesize)

    assert_raises(Lz4rip::DecompressError) do
      @codec.decompress(ct, max_decompressed_size: first.bytesize + second.bytesize - 1)
    end
  end


  it "raises decompress error on garbage" do
    assert_raises(Lz4rip::DecompressError) { @codec.decompress("not a valid lz4 frame") }
  end


  it "raises decompress error on truncated frame" do
    ct = @codec.compress("some data that will compress")
    assert_raises(Lz4rip::DecompressError) { @codec.decompress(ct[0, ct.bytesize / 2]) }
  end


  it "raises decompress error on empty input" do
    assert_raises(Lz4rip::DecompressError) { @codec.decompress("") }
  end


  it "decompress error is standard error subclass" do
    assert_includes Lz4rip::DecompressError.ancestors, StandardError
  end
end


describe "Lz4rip decompression limits" do
  it "no large output string on failed decompress" do
    codec   = Lz4rip::FrameCodec.new
    size    = 1_048_576
    garbage = "\x00".b * size

    GC.start
    before = ObjectSpace.each_object(String).count { |s| s.bytesize >= size }

    10.times do
      assert_raises(Lz4rip::DecompressError) { codec.decompress(garbage) }
    end

    GC.start
    after = ObjectSpace.each_object(String).count { |s| s.bytesize >= size }

    assert_equal before, after,
      "failed decompress should not leak large output strings"
  end
end


describe Lz4rip::Dictionary do
  before do
    @bytes = "header version=1 type=message field1="
  end


  it "stores bytes binary encoded and frozen" do
    d = Lz4rip::Dictionary.new(bytes: @bytes)
    assert_equal @bytes.b, d.bytes
    assert_predicate d.bytes, :frozen?
    assert_equal Encoding::ASCII_8BIT, d.bytes.encoding
  end


  it "defaults id to sha256 le" do
    expected = Digest::SHA256.digest(@bytes)[0, 4].unpack1("V")
    assert_equal expected, Lz4rip::Dictionary.new(bytes: @bytes).id
  end


  it "accepts caller supplied id" do
    d = Lz4rip::Dictionary.new(bytes: @bytes, id: 0xDEAD_BEEF)
    assert_equal 0xDEAD_BEEF, d.id
  end


  it "size reports dict size in bytes" do
    assert_equal @bytes.bytesize, Lz4rip::Dictionary.new(bytes: @bytes).size
  end


  it "immutability and value equality" do
    assert_predicate Lz4rip::Dictionary.new(bytes: @bytes), :frozen?
    assert_equal(
      Lz4rip::Dictionary.new(bytes: @bytes),
      Lz4rip::Dictionary.new(bytes: @bytes.dup),
    )
    assert_equal(
      Lz4rip::Dictionary.new(bytes: @bytes).hash,
      Lz4rip::Dictionary.new(bytes: @bytes.dup).hash,
    )
  end


  it "shareable across ractors" do
    require_ractor

    r = Ractor.new(Lz4rip::Dictionary.new(bytes: @bytes)) { |d| [d.bytes, d.id] }
    got_bytes, got_id = ractor_value(r)
    assert_equal @bytes.b, got_bytes
    assert_equal Digest::SHA256.digest(@bytes)[0, 4].unpack1("V"), got_id
  end
end


describe Lz4rip::FrameCodec, "with a dictionary" do
  before do
    @dict_bytes = "header version=1 type=message field1="
    @dict       = Lz4rip::Dictionary.new(bytes: @dict_bytes)
    @d          = Lz4rip::FrameCodec.new(dict: @dict)
    @no_dict    = Lz4rip::FrameCodec.new
  end


  it "no dict round trip" do
    msg = "the quick brown fox jumps over the lazy dog"
    ct  = @no_dict.compress(msg)
    assert_equal [0x04, 0x22, 0x4D, 0x18], ct.bytes.first(4)
    assert_equal msg, @no_dict.decompress(ct)
  end


  it "dict uses cached id" do
    assert_equal @dict.id, @d.id
  end


  it "string dict derives id" do
    c = Lz4rip::FrameCodec.new(dict: @dict_bytes)
    assert_equal @dict.id, c.id
  end


  it "raises type error for bad dict" do
    assert_raises(TypeError) { Lz4rip::FrameCodec.new(dict: 42) }
  end


  it "has dict reflects construction" do
    assert_predicate @d, :has_dict?
    refute_predicate @no_dict, :has_dict?
  end


  it "size is dict size or zero" do
    assert_equal @dict_bytes.bytesize, @d.size
    assert_equal 0, @no_dict.size
  end


  it "id is nil without dict" do
    assert_nil @no_dict.id
  end


  it "emits lz4 frame magic" do
    ct = @d.compress("header version=1 type=message field1=hello")
    assert_equal [0x04, 0x22, 0x4D, 0x18], ct.bytes.first(4)
  end


  it "raises on dict id mismatch" do
    d2 = Lz4rip::FrameCodec.new(dict: "totally different dictionary payload")
    ct = @d.compress("header version=1 type=message field1=hello")
    assert_raises(Lz4rip::DecompressError) { d2.decompress(ct) }
  end


  it "round trips message sharing dict prefix" do
    msg = "header version=1 type=message field1=hello world"
    ct  = @d.compress(msg)
    assert_equal msg, @d.decompress(ct)
  end


  it "round trips random bytes" do
    msg = Random.bytes(4096)
    assert_equal msg, @d.decompress(@d.compress(msg))
  end


  it "round trips empty string" do
    ct = @d.compress("")
    assert_equal "", @d.decompress(ct)
  end


  it "raises on garbage input" do
    assert_raises(Lz4rip::DecompressError) { @d.decompress("garbage") }
  end


  it "dict compresses better" do
    msg        = @dict_bytes + "payload"
    ct_with    = @d.compress(msg)
    ct_without = @no_dict.compress(msg)
    assert_operator ct_with.bytesize, :<, ct_without.bytesize
  end
end


describe "Lz4rip.compress_bound" do
  it "monotonic" do
    a = Lz4rip.compress_bound(100)
    b = Lz4rip.compress_bound(1_000)
    c = Lz4rip.compress_bound(1_000_000)
    assert_operator a, :<, b
    assert_operator b, :<, c
  end


  it "holds real output" do
    codec = Lz4rip::BlockCodec.new
    [0, 1, 100, 4096, 100_000].each do |n|
      pt    = Random.bytes(n)
      bound = Lz4rip.compress_bound(n)
      ct    = codec.compress(pt)
      assert_operator ct.bytesize, :<=, bound,
        "compress_bound(#{n}) = #{bound} must hold #{ct.bytesize} bytes of ciphertext"
    end
  end
end


describe Lz4rip::BlockCodec, "without a dictionary" do
  before do
    @codec = Lz4rip::BlockCodec.new
  end


  it "has dict is false" do
    refute_predicate @codec, :has_dict?
  end


  it "round trips empty string" do
    ct = @codec.compress("")
    assert_equal "", @codec.decompress(ct, decompressed_size: 0)
  end


  it "round trips ascii text" do
    pt = "the quick brown fox jumps over the lazy dog"
    ct = @codec.compress(pt)
    assert_equal pt, @codec.decompress(ct, decompressed_size: pt.bytesize)
  end


  it "round trips repetitive input and compresses" do
    pt = "A" * 100_000
    ct = @codec.compress(pt)
    assert_operator ct.bytesize, :<, pt.bytesize / 100
    assert_equal pt, @codec.decompress(ct, decompressed_size: pt.bytesize)
  end


  it "round trips across size buckets" do
    [0, 1, 12, 13, 64, 255, 256, 1024, 4096, 65_536, 1_048_576].each do |n|
      pt = Random.bytes(n)
      ct = @codec.compress(pt)
      assert_equal pt, @codec.decompress(ct, decompressed_size: n),
        "round-trip failed at size #{n}"
    end
  end


  it "emits binary encoded output" do
    ct = @codec.compress("hello")
    assert_equal Encoding::ASCII_8BIT, ct.encoding
  end


  it "reuses scratch table" do
    500.times do |i|
      pt = "message #{i} " * (1 + i % 10)
      ct = @codec.compress(pt)
      assert_equal pt, @codec.decompress(ct, decompressed_size: pt.bytesize)
    end
  end


  it "size is zero" do
    assert_equal 0, @codec.size
  end
end


describe Lz4rip::BlockCodec, "with a dictionary" do
  before do
    @dict  = "JSON field prefix: version=1 type=event data="
    @codec = Lz4rip::BlockCodec.new(dict: @dict)
  end


  it "has dict is true" do
    assert_predicate @codec, :has_dict?
  end


  it "round trips" do
    msg = "JSON field prefix: version=1 type=event data=hello"
    ct  = @codec.compress(msg)
    assert_equal msg, @codec.decompress(ct, decompressed_size: msg.bytesize)
  end


  it "decodes with separate receiver" do
    msg = "JSON field prefix: version=1 type=event data=world"
    ct  = @codec.compress(msg)
    receiver = Lz4rip::BlockCodec.new(dict: @dict)
    assert_equal msg, receiver.decompress(ct, decompressed_size: msg.bytesize)
  end


  it "dict compresses better" do
    msg        = "JSON field prefix: version=1 type=event data=x"
    ct_with    = @codec.compress(msg)
    ct_without = Lz4rip::BlockCodec.new.compress(msg)
    assert_operator ct_with.bytesize, :<, ct_without.bytesize
  end


  it "round trips across size buckets" do
    [0, 1, 64, 1024, 65_536].each do |n|
      pt = Random.bytes(n)
      ct = @codec.compress(pt)
      assert_equal pt, @codec.decompress(ct, decompressed_size: n),
        "round-trip failed at size #{n}"
    end
  end


  it "round trips 500 times" do
    msgs = 500.times.map { |i| "JSON field prefix: version=1 type=event data=#{i}" }
    ciphertexts = msgs.map { |m| @codec.compress(m) }
    msgs.zip(ciphertexts).each do |msg, ct|
      assert_equal msg, @codec.decompress(ct, decompressed_size: msg.bytesize)
    end
  end


  it "size counts the dict copies, and the tables from the first compress" do
    codec = Lz4rip::BlockCodec.new(dict: @dict, profile: :fast)
    assert_equal 2 * @dict.bytesize, codec.size
    codec.decompress(Lz4rip::BlockCodec.new(dict: @dict).compress(@dict * 3), decompressed_size: 3 * @dict.bytesize)
    assert_equal 2 * @dict.bytesize, codec.size
    codec.compress(@dict)
    assert_equal 2 * Lz4rip.block_stream_size + 2 * @dict.bytesize, codec.size
  end
end


describe Lz4rip::BlockCodec, "bounded decompression" do
  before do
    @codec = Lz4rip::BlockCodec.new
  end


  it "refuses to write past decompressed size" do
    pt = "X" * 10_000
    ct = @codec.compress(pt)
    assert_raises(Lz4rip::DecompressError) do
      @codec.decompress(ct, decompressed_size: 100)
    end
  end


  it "raises on garbage input" do
    malformed = "\xFF".b
    assert_raises(Lz4rip::DecompressError) do
      @codec.decompress(malformed, decompressed_size: 100)
    end
  end


  it "raises on truncated ciphertext" do
    pt = "X" * 10_000
    ct = @codec.compress(pt)
    assert_raises(Lz4rip::DecompressError) do
      @codec.decompress(ct[0, ct.bytesize / 2], decompressed_size: pt.bytesize)
    end
  end


  it "fuzz random inputs" do
    srand(0xC0DEC)
    10_000.times do
      len = rand(1..1024)
      blob = Random.bytes(len)
      decompressed_size = rand(0..16_384)
      begin
        @codec.decompress(blob, decompressed_size: decompressed_size)
      rescue Lz4rip::DecompressError
        # expected
      end
    end
  end


  it "fuzz mutated valid ciphertexts" do
    srand(0xFA11B1)
    pt = "the quick brown fox jumps over the lazy dog " * 64
    valid = @codec.compress(pt)
    10_000.times do
      mutated = valid.dup
      1.upto(rand(1..3)) do
        i = rand(mutated.bytesize)
        mutated.setbyte(i, rand(256))
      end
      begin
        @codec.decompress(mutated, decompressed_size: pt.bytesize)
      rescue Lz4rip::DecompressError
        # expected for most mutations
      end
    end
  end
end


describe Lz4rip::BlockCodec, "with the ratio profile" do
  # Words from a skewed vocabulary: text where the ratio profile finds more.
  TEXT = begin
    rng   = Random.new(42)
    vocab = Array.new(400) { Array.new(rng.rand(2..9)) { (97 + rng.rand(26)).chr }.join }
    Array.new(6_000) { vocab[(rng.rand**2 * vocab.size).to_i] }.join(" ").b
  end


  it "rejects an unknown profile" do
    assert_raises(ArgumentError) { Lz4rip::BlockCodec.new(profile: :small) }
  end


  it "round trips and a fast codec decodes it" do
    ratio = Lz4rip::BlockCodec.new(profile: :ratio)
    fast  = Lz4rip::BlockCodec.new(profile: :fast)
    [0, 1, 100, 4096, 5000, 100_000].each do |n|
      pt = TEXT * (n / TEXT.bytesize + 1)
      pt = pt.byteslice(0, n)
      ct = ratio.compress(pt)
      assert_equal pt, ratio.decompress(ct, decompressed_size: n)
      assert_equal pt, fast.decompress(ct, decompressed_size: n)
    end
  end


  it "compresses text smaller than the fast profile" do
    ratio = Lz4rip::BlockCodec.new(profile: :ratio).compress(TEXT)
    fast  = Lz4rip::BlockCodec.new(profile: :fast).compress(TEXT)
    assert_operator ratio.bytesize, :<, fast.bytesize
  end


  it "takes a dictionary" do
    dict  = TEXT.byteslice(0, 2_000)
    ratio = Lz4rip::BlockCodec.new(dict: dict, profile: :ratio)
    fast  = Lz4rip::BlockCodec.new(dict: dict, profile: :fast)
    msg   = TEXT.byteslice(500, 600)
    ct    = ratio.compress(msg)
    assert_predicate ratio, :has_dict?
    assert_equal msg, fast.decompress(ct, decompressed_size: msg.bytesize)
    assert_operator ct.bytesize, :<, Lz4rip::BlockCodec.new(profile: :ratio).compress(msg).bytesize
  end


  # The profile's state sits in a box of a few hundred bytes around its tables.
  it "size counts the tables as they are made" do
    codec = Lz4rip::BlockCodec.new(profile: :ratio)
    assert_equal 0, codec.size
    codec.compress(TEXT.byteslice(0, 1_000))
    box = codec.size - 8 * 1024
    assert_includes 0...512, box
    codec.compress(TEXT.byteslice(0, 5_000))
    assert_equal 72 * 1024 + box, codec.size
  end


  it "size with a dictionary counts its tables and both dict copies" do
    dict  = TEXT.byteslice(0, 2_000)
    codec = Lz4rip::BlockCodec.new(dict: dict, profile: :ratio)
    assert_equal 2 * dict.bytesize, codec.size
    codec.compress(TEXT.byteslice(0, 1_000))
    assert_includes 0...512, codec.size - (2 * dict.bytesize + 16 * 1024)
  end


  it "is the default" do
    assert_equal Lz4rip::BlockCodec.new(profile: :ratio).compress(TEXT), Lz4rip::BlockCodec.new.compress(TEXT)
    dict = TEXT.byteslice(0, 2_000)
    msg  = TEXT.byteslice(500, 600)
    assert_equal Lz4rip::BlockCodec.new(dict: dict, profile: :ratio).compress(msg),
                 Lz4rip::BlockCodec.new(dict: dict).compress(msg)
  end


  it "frames use it" do
    frame = Lz4rip::FrameCodec.new.compress(TEXT)
    fast  = Lz4rip::BlockCodec.new(profile: :fast).compress(TEXT)
    assert_operator frame.bytesize, :<, fast.bytesize
    assert_equal TEXT, Lz4rip::FrameCodec.new.decompress(frame)
  end
end


describe Lz4rip::BlockCodec, "with the standard profile" do
  it "round trips with and without a dictionary, and any codec decodes it" do
    dict = TEXT.byteslice(0, 2_000)
    [nil, dict].each do |d|
      standard = Lz4rip::BlockCodec.new(dict: d, profile: :standard)
      other    = Lz4rip::BlockCodec.new(dict: d, profile: :fast)
      [0, 1, 100, 4096, 5000, 100_000].each do |n|
        pt = (TEXT * (n / TEXT.bytesize + 1)).byteslice(0, n)
        ct = standard.compress(pt)
        assert_equal pt, standard.decompress(ct, decompressed_size: n)
        assert_equal pt, other.decompress(ct, decompressed_size: n)
      end
    end
  end


  it "compresses text no larger than the fast profile" do
    standard = Lz4rip::BlockCodec.new(profile: :standard).compress(TEXT)
    fast     = Lz4rip::BlockCodec.new(profile: :fast).compress(TEXT)
    assert_operator standard.bytesize, :<=, fast.bytesize
  end
end


describe Lz4rip::BlockCodec, "declared size" do
  before do
    @codec = Lz4rip::BlockCodec.new
    @pt    = "X" * 10_000
    @ct    = @codec.compress(@pt)
  end


  it "rejects a size the input cannot decode to" do
    error = assert_raises(Lz4rip::DecompressError) do
      @codec.decompress(@ct, decompressed_size: 255 * @ct.bytesize + 1)
    end
    assert_match(/cannot decode/, error.message)
    assert_raises(Lz4rip::DecompressError) do
      @codec.decompress("\x00".b, decompressed_size: 1 << 60)
    end
  end


  it "accepts the largest size the input can decode to" do
    assert_equal @pt, @codec.decompress(@ct, decompressed_size: 255 * @ct.bytesize)
  end


  it "rejects a size above max_decompressed_size:" do
    assert_raises(Lz4rip::DecompressError) do
      @codec.decompress(@ct, decompressed_size: @pt.bytesize, max_decompressed_size: @pt.bytesize - 1)
    end
    assert_equal @pt, @codec.decompress(@ct, decompressed_size: @pt.bytesize, max_decompressed_size: @pt.bytesize)
  end
end


describe Lz4rip::BlockCodec, "with the wrong dictionary" do
  before do
    @dict_a = ("header version=1 type=message field=" * 3).b
    @dict_b = ("totally different dictionary payload here " * 3).b
  end


  it "does not crash with wrong dict" do
    sender   = Lz4rip::BlockCodec.new(dict: @dict_a)
    receiver = Lz4rip::BlockCodec.new(dict: @dict_b)
    msg = "header version=1 type=message field=hello"
    ct  = sender.compress(msg)

    begin
      out = receiver.decompress(ct, decompressed_size: msg.bytesize)
      refute_equal msg, out
    rescue Lz4rip::DecompressError
      # also fine
    end
  end


  it "does not crash without dict" do
    sender   = Lz4rip::BlockCodec.new(dict: @dict_a)
    receiver = Lz4rip::BlockCodec.new
    msg = "header version=1 type=message field=hello"
    ct  = sender.compress(msg)

    begin
      out = receiver.decompress(ct, decompressed_size: msg.bytesize)
      refute_equal msg, out
    rescue Lz4rip::DecompressError
      # also fine
    end
  end
end


describe Lz4rip::DictTrainer do
  def json_msg(i)
    %Q({"ts":"2026-04-27T12:00:00.#{format("%04d", i)}Z","level":"INFO","service":"api-gw","trace":"#{format("%08x", i)}","method":"GET","path":"/v1/users/#{format("%04d", i)}","status":200,"latency_ms":#{10 + i % 490},"region":"us-east-1"})
  end


  it "caps max dict size at 65535" do
    t = Lz4rip::DictTrainer.new(100_000)
    assert_equal 65535, t.max_dict_size
  end


  it "starts with zero samples" do
    t = Lz4rip::DictTrainer.new(2048)
    assert_equal 0, t.sample_count
    assert_equal 0, t.total_bytes
    refute_predicate t, :trained?
  end


  it "sample coercion can call back into trainer" do
    trainer = Lz4rip::DictTrainer.new(2048)
    sample = Object.new
    sample.define_singleton_method(:to_str) do
      trainer.sample_count
      "training sample"
    end

    assert_nil trainer.add_sample(sample)
    assert_equal 1, trainer.sample_count
    assert_equal 15, trainer.total_bytes
  end


  it "sample coercion preserves throw" do
    trainer = Lz4rip::DictTrainer.new(2048)
    sample = Object.new
    sample.define_singleton_method(:to_str) { throw :sample, :escaped }

    assert_equal :escaped, catch(:sample) { trainer.add_sample(sample) }
    assert_equal 0, trainer.sample_count
    assert_nil trainer.add_sample("usable sample")
  end


  it "sample coercion can consume trainer" do
    trainer = Lz4rip::DictTrainer.new(2048)
    sample = Object.new
    sample.define_singleton_method(:to_str) do
      trainer.train
      "training sample"
    end

    assert_raises(RuntimeError) { trainer.add_sample(sample) }
    assert_predicate trainer, :trained?
  end


  it "trains nonempty dict from 100 json samples" do
    t = Lz4rip::DictTrainer.new(2048)
    100.times { |i| t.add_sample(json_msg(i)) }
    assert_operator t.sample_count, :>, 0
    assert_operator t.total_bytes, :>, 0

    dict = t.train
    assert_predicate t, :trained?
    refute_empty dict
    assert_operator dict.bytesize, :<=, 2048
    assert_equal Encoding::ASCII_8BIT, dict.encoding
  end


  it "trained dict improves block codec compression" do
    t = Lz4rip::DictTrainer.new(2048)
    200.times { |i| t.add_sample(json_msg(i)) }
    dict = t.train

    codec    = Lz4rip::BlockCodec.new(dict: dict)
    no_dict  = Lz4rip::BlockCodec.new
    msg      = json_msg(9999)
    ct_with  = codec.compress(msg)
    ct_plain = no_dict.compress(msg)
    assert_operator ct_with.bytesize, :<, ct_plain.bytesize
    assert_equal msg, codec.decompress(ct_with, decompressed_size: msg.bytesize)
  end


  it "trains tiny dicts" do
    (4..32).each do |size|
      t = Lz4rip::DictTrainer.new(size)
      20.times { |i| t.add_sample(json_msg(i)) }
      dict = t.train
      assert_operator dict.bytesize, :<=, size

      codec = Lz4rip::BlockCodec.new(dict: dict)
      msg   = json_msg(999)
      assert_equal msg, codec.decompress(codec.compress(msg), decompressed_size: msg.bytesize)
    end
  end


  it "returns empty dict with fewer than 2 samples" do
    t = Lz4rip::DictTrainer.new(2048)
    t.add_sample("hello world")
    assert_equal "", t.train
  end


  it "skips samples shorter than 4 bytes" do
    t = Lz4rip::DictTrainer.new(2048)
    t.add_sample("hi")
    assert_equal 0, t.sample_count
  end


  it "truncates oversized samples" do
    t = Lz4rip::DictTrainer.new(64)
    t.add_sample("x" * 200)
    assert_equal 1, t.sample_count
  end


  it "evicts old samples when budget exceeded" do
    t = Lz4rip::DictTrainer.new(2048)
    200.times { |i| t.add_sample(json_msg(i)) }
    assert_operator t.total_bytes, :<=, 2048 * 8
    assert_operator t.sample_count, :<, 200
  end


  it "raises runtime error on double train" do
    t = Lz4rip::DictTrainer.new(2048)
    10.times { |i| t.add_sample(json_msg(i)) }
    t.train
    assert_raises(RuntimeError) { t.train }
  end


  it "raises runtime error on add sample after train" do
    t = Lz4rip::DictTrainer.new(2048)
    t.add_sample("hello world")
    t.train
    assert_raises(RuntimeError) { t.add_sample("more data") }
  end


  it "raises runtime error on sample count after train" do
    t = Lz4rip::DictTrainer.new(2048)
    t.train
    assert_raises(RuntimeError) { t.sample_count }
  end


  it "raises runtime error on total bytes after train" do
    t = Lz4rip::DictTrainer.new(2048)
    t.train
    assert_raises(RuntimeError) { t.total_bytes }
  end


  it "cannot cross ractor boundaries" do
    require_ractor

    t = Lz4rip::DictTrainer.new(2048)
    assert_raises(TypeError, Ractor::IsolationError) do
      Ractor.new(t) { |tr| tr.add_sample("data") }
    end
  end
end


describe "Lz4rip Ractor safety" do
  before do
    require_ractor
  end


  it "compress decompress inside ractor" do
    r = Ractor.new do
      codec = Lz4rip::FrameCodec.new
      pt    = "hello from inside a ractor " * 100
      ct    = codec.compress(pt)
      [ct.bytesize, codec.decompress(ct) == pt]
    end
    size, ok = ractor_value(r)
    assert_equal true, ok
    assert_operator size, :>, 0
  end


  it "frame codec with dict is ractor shareable" do
    bytes = +"shared dict prefix "
    codec = Lz4rip::FrameCodec.new(dict: bytes)
    refute_predicate bytes, :frozen?
    bytes.replace("changed")
    assert Ractor.shareable?(codec)
    r = Ractor.new(codec) do |shared|
      input = "shared dict prefix body"
      shared.decompress(shared.compress(input)) == input
    end
    assert_equal true, ractor_value(r)
  end


  it "shares one frame codec across ractors" do
    codec = Lz4rip::FrameCodec.new
    assert_predicate codec, :frozen?
    assert Ractor.shareable?(codec)
    ractors = 4.times.map do |i|
      Ractor.new(codec, i) do |shared, index|
        input = "shared payload #{index} " * 20_000
        10.times do
          raise "round trip mismatch" unless shared.decompress(shared.compress(input)) == input
        end
        :ok
      end
    end
    assert_equal [:ok] * 4, ractors.map { |ractor| ractor_value(ractor) }
  end


  it "block codec is per ractor" do
    r = Ractor.new do
      c   = Lz4rip::BlockCodec.new
      msg = "ractor local payload " * 50
      ct  = c.compress(msg)
      c.decompress(ct, decompressed_size: msg.bytesize) == msg
    end
    assert_equal true, ractor_value(r)
  end


  it "block codec cannot cross ractor boundaries" do
    codec = Lz4rip::BlockCodec.new
    assert_raises(TypeError, Ractor::IsolationError) do
      Ractor.new(codec) { |c| c.compress("payload") }
    end
  end


  it "multiple ractors compress in parallel" do
    ractors = 4.times.map do |i|
      Ractor.new(i) do |idx|
        codec = Lz4rip::FrameCodec.new
        pt    = "ractor #{idx} payload " * 1000
        1000.times do
          ct = codec.compress(pt)
          raise "mismatch in ractor #{idx}" unless codec.decompress(ct) == pt
        end
        :ok
      end
    end
    results = ractors.map { |r| ractor_value(r) }
    assert_equal [:ok, :ok, :ok, :ok], results
  end
end


describe "Lz4rip native interruptions" do
  it "interrupted compression releases codec and leaves input mutable" do
    interrupted_error = Class.new(StandardError)
    skip "requires MRI GVL" unless RUBY_ENGINE == "ruby"

    codecs = [Lz4rip::FrameCodec.new, Lz4rip::BlockCodec.new, Lz4rip::BlockCodec.new(dict: "dictionary")]
    codecs.each do |codec|
      input = Random.bytes(64 * 1024 * 1024)
      worker = Thread.new do
        codec.compress(input)
      rescue interrupted_error => error
        error
      end
      worker.report_on_exception = false

      begin
        assert wait_without_gvl(worker), "compression did not release the GVL"
        worker.raise(interrupted_error)
        assert_instance_of interrupted_error, worker.value
        input.replace("usable")
        assert_equal "usable", input
        assert_equal input, decompress(codec, codec.compress(input), input.bytesize)
      ensure
        worker.kill if worker.alive?
        worker.join
      end
    end
  end


  it "killed compression leaves input mutable" do
    skip "requires MRI GVL" unless RUBY_ENGINE == "ruby"

    codec = Lz4rip::FrameCodec.new
    input = Random.bytes(64 * 1024 * 1024)
    worker = Thread.new { codec.compress(input) }
    worker.report_on_exception = false
    begin
      assert wait_without_gvl(worker), "compression did not release the GVL"
      worker.kill
      assert_nil worker.value
      input.replace("usable")
      assert_equal "usable", input
    ensure
      worker.kill if worker.alive?
      worker.join
    end
  end


  it "compression without the GVL keeps the input it was given" do
    skip "requires MRI GVL" unless RUBY_ENGINE == "ruby"

    codec = Lz4rip::BlockCodec.new(dict: "dictionary")
    large_input = Random.bytes(128 * 1024 * 1024)
    large_expected = large_input.byteslice(0, 4096)
    small_input = +"small mutable input"
    small_expected = small_input.dup
    large_worker = Thread.new { codec.compress(large_input) }
    small_worker = nil

    begin
      assert wait_without_gvl(large_worker), "large compression did not release the GVL"
      small_worker = Thread.new { codec.compress(small_input) }
      assert wait_without_gvl(small_worker), "contended small compression did not release the GVL"
      small_input.replace("changed")
      large_input.bytesplice(0, 4096, "\0" * 4096)
      assert_equal "changed", small_input
      assert_equal small_expected, decompress(codec, small_worker.value, small_expected.bytesize)
      large_output = decompress(codec, large_worker.value, large_input.bytesize)
      assert_equal large_expected, large_output.byteslice(0, 4096)
    ensure
      [small_worker, large_worker].compact.each do |worker|
        worker.kill if worker.alive?
        worker.join
      end
    end
  end


  it "threads compress one mutable input at once" do
    input = Random.bytes(4 * 1024 * 1024)
    expected = input.dup
    workers = 4.times.map do
      Thread.new do
        codec = Lz4rip::FrameCodec.new
        3.times.map { codec.compress(input) }
      end
    end

    workers.each do |worker|
      worker.value.each do |compressed|
        assert_equal expected, decompress(Lz4rip::FrameCodec.new, compressed, expected.bytesize)
      end
    end
  end

  private

  def decompress(codec, compressed, size)
    codec.is_a?(Lz4rip::BlockCodec) ? codec.decompress(compressed, decompressed_size: size) : codec.decompress(compressed)
  end

  # A thread inside a native call without the GVL reports "sleep".
  def wait_without_gvl(worker)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    while worker.alive? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      return true if worker.status == "sleep"
      Thread.pass
    end
    false
  end
end


describe "Lz4rip native coercion" do
  it "decompression borrows input after size coercion" do
    [Lz4rip::FrameCodec.new, Lz4rip::BlockCodec.new].each do |codec|
      input = codec.compress("old")
      expected = "replacement payload " * 500
      size = Object.new
      size.define_singleton_method(:to_int) do
        input.replace(codec.compress(expected))
        expected.bytesize
      end

      actual = codec._decompress(input, size)
      assert_equal expected, actual
    end
  end
end

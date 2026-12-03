package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"strconv"
	"sync"
	"time"

	repb "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
	bspb "google.golang.org/genproto/googleapis/bytestream"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
)

func digest(b []byte) *repb.Digest {
	h := sha256.Sum256(b)
	return &repb.Digest{Hash: hex.EncodeToString(h[:]), SizeBytes: int64(len(b))}
}

func must(err error) {
	if err != nil {
		fmt.Println("FAIL:", err)
		os.Exit(1)
	}
}

func main() {
	mode := os.Args[1]
	if mode == "bulk" {
		kib, total := 16, 40000
		if len(os.Args) > 3 {
			kib, _ = strconv.Atoi(os.Args[2])
			total, _ = strconv.Atoi(os.Args[3])
		}
		bulk(kib, total)
		return
	}
	conn, err := grpc.NewClient("localhost:9092", grpc.WithTransportCredentials(insecure.NewCredentials()))
	must(err)
	ctx := context.Background()
	cas := repb.NewContentAddressableStorageClient(conn)
	ac := repb.NewActionCacheClient(conn)
	bs := bspb.NewByteStreamClient(conn)
	small := []byte("hello from cef-distro")
	big := bytes.Repeat([]byte("0123456789abcdef"), 4<<20/16*3) // 12 MiB
	action := []byte("fake action")
	sd, bd, ad := digest(small), digest(big), digest(action)
	if mode == "write" {
		caps, err := repb.NewCapabilitiesClient(conn).GetCapabilities(ctx, &repb.GetCapabilitiesRequest{})
		must(err)
		fmt.Println("capabilities: cache", caps.CacheCapabilities != nil, "exec", caps.ExecutionCapabilities)
		_, err = cas.BatchUpdateBlobs(ctx, &repb.BatchUpdateBlobsRequest{Requests: []*repb.BatchUpdateBlobsRequest_Request{{Digest: sd, Data: small}}})
		must(err)
		w, err := bs.Write(ctx)
		must(err)
		name := fmt.Sprintf("uploads/00000000-0000-0000-0000-000000000001/blobs/%s/%d", bd.Hash, bd.SizeBytes)
		for off := 0; off < len(big); off += 1 << 20 {
			end := min(off+1<<20, len(big))
			must(w.Send(&bspb.WriteRequest{ResourceName: name, WriteOffset: int64(off), Data: big[off:end], FinishWrite: end == len(big)}))
			name = ""
		}
		_, err = w.CloseAndRecv()
		must(err)
		_, err = ac.UpdateActionResult(ctx, &repb.UpdateActionResultRequest{ActionDigest: ad, ActionResult: &repb.ActionResult{
			OutputFiles: []*repb.OutputFile{{Path: "out/a.o", Digest: bd}, {Path: "out/a.d", Digest: sd}}}})
		must(err)
		// A blob whose content does not match its digest must be refused.
		resp, err := cas.BatchUpdateBlobs(ctx, &repb.BatchUpdateBlobsRequest{Requests: []*repb.BatchUpdateBlobsRequest_Request{{Digest: sd, Data: []byte("tampered")}}})
		if err == nil && resp.Responses[0].Status.GetCode() == 0 {
			fmt.Println("FAIL: mismatched blob accepted")
			os.Exit(1)
		}
		fmt.Println("write ok")
		return
	}
	r, err := ac.GetActionResult(ctx, &repb.GetActionResultRequest{ActionDigest: ad})
	must(err)
	fmt.Println("action result outputs:", len(r.OutputFiles))
	missing, err := cas.FindMissingBlobs(ctx, &repb.FindMissingBlobsRequest{BlobDigests: []*repb.Digest{sd, bd, digest([]byte("absent"))}})
	must(err)
	fmt.Println("missing:", len(missing.MissingBlobDigests), "(want 1)")
	rd, err := bs.Read(ctx, &bspb.ReadRequest{ResourceName: fmt.Sprintf("blobs/%s/%d", bd.Hash, bd.SizeBytes)})
	must(err)
	var got bytes.Buffer
	for {
		m, err := rd.Recv()
		if err == io.EOF {
			break
		}
		must(err)
		got.Write(m.Data)
	}
	b, err := cas.BatchReadBlobs(ctx, &repb.BatchReadBlobsRequest{Digests: []*repb.Digest{sd}})
	must(err)
	if !bytes.Equal(got.Bytes(), big) || !bytes.Equal(b.Responses[0].Data, small) || len(r.OutputFiles) != 2 || len(missing.MissingBlobDigests) != 1 {
		fmt.Println("FAIL: read back differs")
		os.Exit(1)
	}
	fmt.Println("read ok")
}

// bulk uploads total distinct blobs of kib KiB from 32 workers, in batches of
// at most 50 blobs and 3 MiB, about what a Chromium build's compile uploads look like, and
// reports the rate.
func bulk(kib, total int) {
	conn, err := grpc.NewClient("localhost:9092", grpc.WithTransportCredentials(insecure.NewCredentials()))
	must(err)
	cas := repb.NewContentAddressableStorageClient(conn)
	perBatch := max(1, min(50, 3*1024/kib))
	const workers = 32
	perWorker := total / workers
	start := time.Now()
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			for done := 0; done < perWorker; {
				req := &repb.BatchUpdateBlobsRequest{}
				for i := 0; i < perBatch && done < perWorker; i, done = i+1, done+1 {
					seed := []byte(fmt.Sprintf("%d-%d-%d.", kib, w, done))
					data := bytes.Repeat(seed, kib*1024/len(seed)+1)[:kib*1024]
					req.Requests = append(req.Requests, &repb.BatchUpdateBlobsRequest_Request{Digest: digest(data), Data: data})
				}
				resp, err := cas.BatchUpdateBlobs(context.Background(), req)
				must(err)
				for _, r := range resp.Responses {
					if r.Status.GetCode() != 0 {
						must(fmt.Errorf("blob refused: %v", r.Status))
					}
				}
			}
		}(w)
	}
	wg.Wait()
	d := time.Since(start)
	n := perWorker * workers
	fmt.Printf("bulk: %d blobs of %d KiB in %s (%.0f blobs/s, %.0f MB/s)\n", n, kib, d.Round(time.Millisecond),
		float64(n)/d.Seconds(), float64(n*kib)/1024/d.Seconds())
}

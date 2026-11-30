import { Kysely } from 'kysely';
import { AssetMetadataKey, AssetStatus, AssetVisibility, SyncEntityType, SyncRequestType } from 'src/enum.js';
import { AssetRepository } from 'src/repositories/asset.repository.js';
import { DB } from 'src/schema/index.js';
import { SyncTestContext } from 'test/medium.factory.js';
import { getKyselyDB } from 'test/utils.js';

let defaultDatabase: Kysely<DB>;

const ownTypes = [SyncRequestType.AssetsV2, SyncRequestType.AssetExifsV1, SyncRequestType.AssetMetadataV1];
const partnerTypes = [SyncRequestType.PartnerAssetsV2, SyncRequestType.PartnerAssetExifsV1];

const setup = async () => {
  const ctx = new SyncTestContext(defaultDatabase);
  const { auth, user, session } = await ctx.newSyncAuthUser();
  return { auth, user, session, ctx };
};

const newPartialAsset = async (ctx: SyncTestContext, ownerId: string) => {
  const { asset } = await ctx.newAsset({ ownerId, status: AssetStatus.Partial, visibility: AssetVisibility.Hidden });
  await ctx.newExif({ assetId: asset.id, fileSizeInByte: 1024 });
  await ctx
    .get(AssetRepository)
    .upsertMetadata(asset.id, [{ key: AssetMetadataKey.MobileApp, value: { iCloudId: 'partial-icloud-id' } }]);
  return asset;
};

beforeAll(async () => {
  defaultDatabase = await getKyselyDB();
});

describe('partial assets', () => {
  it('should not sync a partial asset or its exif and metadata', async () => {
    const { auth, ctx } = await setup();
    await newPartialAsset(ctx, auth.user.id);

    await ctx.assertSyncIsComplete(auth, ownTypes);
  });

  it('should sync the asset, exif and metadata once the upload completes', async () => {
    const { auth, ctx } = await setup();
    const asset = await newPartialAsset(ctx, auth.user.id);

    const initial = await ctx.syncStream(auth, ownTypes);
    expect(initial).toEqual([expect.objectContaining({ type: SyncEntityType.SyncCompleteV1 })]);
    await ctx.syncAckAll(auth, initial);

    await ctx.get(AssetRepository).setComplete(asset.id);

    const response = await ctx.syncStream(auth, ownTypes);
    expect(response).toEqual([
      expect.objectContaining({
        type: SyncEntityType.AssetV2,
        data: expect.objectContaining({ id: asset.id, visibility: AssetVisibility.Timeline }),
      }),
      expect.objectContaining({
        type: SyncEntityType.AssetExifV1,
        data: expect.objectContaining({ assetId: asset.id, fileSizeInByte: 1024 }),
      }),
      expect.objectContaining({
        type: SyncEntityType.AssetMetadataV1,
        data: expect.objectContaining({ assetId: asset.id, value: { iCloudId: 'partial-icloud-id' } }),
      }),
      expect.objectContaining({ type: SyncEntityType.SyncCompleteV1 }),
    ]);

    await ctx.syncAckAll(auth, response);
    await ctx.assertSyncIsComplete(auth, ownTypes);
  });

  it('should not sync a partner partial asset or its exif', async () => {
    const { auth, ctx } = await setup();
    const { user: partner } = await ctx.newUser();
    await ctx.newPartner({ sharedById: partner.id, sharedWithId: auth.user.id });
    await newPartialAsset(ctx, partner.id);

    await ctx.assertSyncIsComplete(auth, partnerTypes);
  });

  it('should sync a partner asset once the upload completes', async () => {
    const { auth, ctx } = await setup();
    const { user: partner } = await ctx.newUser();
    await ctx.newPartner({ sharedById: partner.id, sharedWithId: auth.user.id });
    const asset = await newPartialAsset(ctx, partner.id);

    const initial = await ctx.syncStream(auth, partnerTypes);
    await ctx.syncAckAll(auth, initial);

    await ctx.get(AssetRepository).setComplete(asset.id);

    const response = await ctx.syncStream(auth, partnerTypes);
    expect(response).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          type: SyncEntityType.PartnerAssetV2,
          data: expect.objectContaining({ id: asset.id }),
        }),
        expect.objectContaining({
          type: SyncEntityType.PartnerAssetExifV1,
          data: expect.objectContaining({ assetId: asset.id }),
        }),
      ]),
    );
  });

  it('should not report a partial asset as an existing upload by checksum', async () => {
    const { auth, ctx } = await setup();
    const asset = await newPartialAsset(ctx, auth.user.id);

    await expect(ctx.get(AssetRepository).getByChecksums(auth.user.id, [asset.checksum])).resolves.toEqual([]);
  });
});

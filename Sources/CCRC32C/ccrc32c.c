#include "include/ccrc32c.h"

#include <string.h>

/*
 * The digest covers every byte on the wire in both directions, so this sits
 * in the throughput path. Apple silicon and SSE4.2 x86-64 have a CRC32C
 * instruction; the table fallback remains for other hardware and is checked
 * by the same golden vectors.
 *
 * On hardware CRC32C platforms, a single serial crc32cd chain is bounded by
 * the instruction's carried latency (~2-3 cycles -> ~10.8 GiB/s on Apple
 * Silicon). Processing 4 independent 1024-byte (4 KiB total) or 256-byte
 * (1 KiB total) lanes in parallel hides instruction latency across multiple
 * CRC pipelines (~30-32 GiB/s, ~3x throughput), combining the 4 lanes via
 * precomputed GF(2) zero-shift nibble tables in .rodata (zero runtime init).
 */

#if defined(__aarch64__)
#define XVOLUME_CRC32C_HW 1
static inline uint32_t xvol_crc32c_u64(uint32_t crc, uint64_t v) {
    return __builtin_arm_crc32cd(crc, v);
}
static inline uint32_t xvol_crc32c_u32(uint32_t crc, uint32_t v) {
    return __builtin_arm_crc32cw(crc, v);
}
static inline uint32_t xvol_crc32c_u16(uint32_t crc, uint16_t v) {
    return __builtin_arm_crc32ch(crc, v);
}
static inline uint32_t xvol_crc32c_u8(uint32_t crc, uint8_t v) {
    return __builtin_arm_crc32cb(crc, v);
}
#elif defined(__x86_64__) && defined(__SSE4_2__)
#define XVOLUME_CRC32C_HW 1
#include <nmmintrin.h>
static inline uint32_t xvol_crc32c_u64(uint32_t crc, uint64_t v) {
    return (uint32_t)_mm_crc32_u64(crc, v);
}
static inline uint32_t xvol_crc32c_u32(uint32_t crc, uint32_t v) {
    return _mm_crc32_u32(crc, v);
}
static inline uint32_t xvol_crc32c_u16(uint32_t crc, uint16_t v) {
    return _mm_crc32_u16(crc, v);
}
static inline uint32_t xvol_crc32c_u8(uint32_t crc, uint8_t v) {
    return _mm_crc32_u8(crc, v);
}
#else
#define XVOLUME_CRC32C_HW 0
#include <pthread.h>
#endif

#if XVOLUME_CRC32C_HW

/*
 * Precomputed GF(2) shift tables for reflected Castagnoli polynomial 0x82F63B78:
 *   xvol_shift_nibble(g_shift_N, c) == xvolume_crc32c(c, zeros[N], N)
 * Used to combine 4 parallel CRC32C lanes:
 *   CRC(A || B || C || D, init) = shift(c0, 3*B) ^ shift(c1, 2*B) ^ shift(c2, B) ^ c3.
 */
static const uint32_t g_shift_256[8][16] = {
    { 0x00000000u, 0xDCB17AA4u, 0xBC8E83B9u, 0x603FF91Du, 0x7CF17183u, 0xA0400B27u, 0xC07FF23Au, 0x1CCE889Eu,
      0xF9E2E306u, 0x255399A2u, 0x456C60BFu, 0x99DD1A1Bu, 0x85139285u, 0x59A2E821u, 0x399D113Cu, 0xE52C6B98u },
    { 0x00000000u, 0xF629B0FDu, 0xE9BF170Bu, 0x1F96A7F6u, 0xD69258E7u, 0x20BBE81Au, 0x3F2D4FECu, 0xC904FF11u,
      0xA8C8C73Fu, 0x5EE177C2u, 0x4177D034u, 0xB75E60C9u, 0x7E5A9FD8u, 0x88732F25u, 0x97E588D3u, 0x61CC382Eu },
    { 0x00000000u, 0x547DF88Fu, 0xA8FBF11Eu, 0xFC860991u, 0x541B94CDu, 0x00666C42u, 0xFCE065D3u, 0xA89D9D5Cu,
      0xA837299Au, 0xFC4AD115u, 0x00CCD884u, 0x54B1200Bu, 0xFC2CBD57u, 0xA85145D8u, 0x54D74C49u, 0x00AAB4C6u },
    { 0x00000000u, 0x558225C5u, 0xAB044B8Au, 0xFE866E4Fu, 0x53E4E1E5u, 0x0666C420u, 0xF8E0AA6Fu, 0xAD628FAAu,
      0xA7C9C3CAu, 0xF24BE60Fu, 0x0CCD8840u, 0x594FAD85u, 0xF42D222Fu, 0xA1AF07EAu, 0x5F2969A5u, 0x0AAB4C60u },
    { 0x00000000u, 0x4A7FF165u, 0x94FFE2CAu, 0xDE8013AFu, 0x2C13B365u, 0x666C4200u, 0xB8EC51AFu, 0xF293A0CAu,
      0x582766CAu, 0x125897AFu, 0xCCD88400u, 0x86A77565u, 0x7434D5AFu, 0x3E4B24CAu, 0xE0CB3765u, 0xAAB4C600u },
    { 0x00000000u, 0xB04ECD94u, 0x6571EDD9u, 0xD53F204Du, 0xCAE3DBB2u, 0x7AAD1626u, 0xAF92366Bu, 0x1FDCFBFFu,
      0x902BC195u, 0x20650C01u, 0xF55A2C4Cu, 0x4514E1D8u, 0x5AC81A27u, 0xEA86D7B3u, 0x3FB9F7FEu, 0x8FF73A6Au },
    { 0x00000000u, 0x25BBF5DBu, 0x4B77EBB6u, 0x6ECC1E6Du, 0x96EFD76Cu, 0xB35422B7u, 0xDD983CDAu, 0xF823C901u,
      0x2833D829u, 0x0D882DF2u, 0x6344339Fu, 0x46FFC644u, 0xBEDC0F45u, 0x9B67FA9Eu, 0xF5ABE4F3u, 0xD0101128u },
    { 0x00000000u, 0x5067B052u, 0xA0CF60A4u, 0xF0A8D0F6u, 0x4472B7B9u, 0x141507EBu, 0xE4BDD71Du, 0xB4DA674Fu,
      0x88E56F72u, 0xD882DF20u, 0x282A0FD6u, 0x784DBF84u, 0xCC97D8CBu, 0x9CF06899u, 0x6C58B86Fu, 0x3C3F083Du },
};

static const uint32_t g_shift_512[8][16] = {
    { 0x00000000u, 0xBD6F81F8u, 0x7F337501u, 0xC25CF4F9u, 0xFE66EA02u, 0x43096BFAu, 0x81559F03u, 0x3C3A1EFBu,
      0xF921A2F5u, 0x444E230Du, 0x8612D7F4u, 0x3B7D560Cu, 0x074748F7u, 0xBA28C90Fu, 0x78743DF6u, 0xC51BBC0Eu },
    { 0x00000000u, 0xF7AF331Bu, 0xEAB210C7u, 0x1D1D23DCu, 0xD088577Fu, 0x27276464u, 0x3A3A47B8u, 0xCD9574A3u,
      0xA4FCD80Fu, 0x5353EB14u, 0x4E4EC8C8u, 0xB9E1FBD3u, 0x74748F70u, 0x83DBBC6Bu, 0x9EC69FB7u, 0x6969ACACu },
    { 0x00000000u, 0x4C15C6EFu, 0x982B8DDEu, 0xD43E4B31u, 0x35BB6D4Du, 0x79AEABA2u, 0xAD90E093u, 0xE185267Cu,
      0x6B76DA9Au, 0x27631C75u, 0xF35D5744u, 0xBF4891ABu, 0x5ECDB7D7u, 0x12D87138u, 0xC6E63A09u, 0x8AF3FCE6u },
    { 0x00000000u, 0xD6EDB534u, 0xA8371C99u, 0x7EDAA9ADu, 0x55824FC3u, 0x836FFAF7u, 0xFDB5535Au, 0x2B58E66Eu,
      0xAB049F86u, 0x7DE92AB2u, 0x0333831Fu, 0xD5DE362Bu, 0xFE86D045u, 0x286B6571u, 0x56B1CCDCu, 0x805C79E8u },
    { 0x00000000u, 0x53E549FDu, 0xA7CA93FAu, 0xF42FDA07u, 0x4A795105u, 0x199C18F8u, 0xEDB3C2FFu, 0xBE568B02u,
      0x94F2A20Au, 0xC717EBF7u, 0x333831F0u, 0x60DD780Du, 0xDE8BF30Fu, 0x8D6EBAF2u, 0x794160F5u, 0x2AA42908u },
    { 0x00000000u, 0x2C0932E5u, 0x581265CAu, 0x741B572Fu, 0xB024CB94u, 0x9C2DF971u, 0xE836AE5Eu, 0xC43F9CBBu,
      0x65A5E1D9u, 0x49ACD33Cu, 0x3DB78413u, 0x11BEB6F6u, 0xD5812A4Du, 0xF98818A8u, 0x8D934F87u, 0xA19A7D62u },
    { 0x00000000u, 0xCB4BC3B2u, 0x937BF195u, 0x58303227u, 0x231B95DBu, 0xE8505669u, 0xB060644Eu, 0x7B2BA7FCu,
      0x46372BB6u, 0x8D7CE804u, 0xD54CDA23u, 0x1E071991u, 0x652CBE6Du, 0xAE677DDFu, 0xF6574FF8u, 0x3D1C8C4Au },
    { 0x00000000u, 0x8C6E576Cu, 0x1D30D829u, 0x915E8F45u, 0x3A61B052u, 0xB60FE73Eu, 0x2751687Bu, 0xAB3F3F17u,
      0x74C360A4u, 0xF8AD37C8u, 0x69F3B88Du, 0xE59DEFE1u, 0x4EA2D0F6u, 0xC2CC879Au, 0x539208DFu, 0xDFFC5FB3u },
};

static const uint32_t g_shift_768[8][16] = {
    { 0x00000000u, 0x8D96551Cu, 0x1EC0DCC9u, 0x935689D5u, 0x3D81B992u, 0xB017EC8Eu, 0x2341655Bu, 0xAED73047u,
      0x7B037324u, 0xF6952638u, 0x65C3AFEDu, 0xE855FAF1u, 0x4682CAB6u, 0xCB149FAAu, 0x5842167Fu, 0xD5D44363u },
    { 0x00000000u, 0xF606E648u, 0xE9E1BA61u, 0x1FE75C29u, 0xD62F0233u, 0x2029E47Bu, 0x3FCEB852u, 0xC9C85E1Au,
      0xA9B27297u, 0x5FB494DFu, 0x4053C8F6u, 0xB6552EBEu, 0x7F9D70A4u, 0x899B96ECu, 0x967CCAC5u, 0x607A2C8Du },
    { 0x00000000u, 0x568893DFu, 0xAD1127BEu, 0xFB99B461u, 0x5FCE398Du, 0x0946AA52u, 0xF2DF1E33u, 0xA4578DECu,
      0xBF9C731Au, 0xE914E0C5u, 0x128D54A4u, 0x4405C77Bu, 0xE0524A97u, 0xB6DAD948u, 0x4D436D29u, 0x1BCBFEF6u },
    { 0x00000000u, 0x7AD490C5u, 0xF5A9218Au, 0x8F7DB14Fu, 0xEEBE35E5u, 0x946AA520u, 0x1B17146Fu, 0x61C384AAu,
      0xD8901D3Bu, 0xA2448DFEu, 0x2D393CB1u, 0x57EDAC74u, 0x362E28DEu, 0x4CFAB81Bu, 0xC3870954u, 0xB9539991u },
    { 0x00000000u, 0xB4CC4C87u, 0x6C74EFFFu, 0xD8B8A378u, 0xD8E9DFFEu, 0x6C259379u, 0xB49D3001u, 0x00517C86u,
      0xB43FC90Du, 0x00F3858Au, 0xD84B26F2u, 0x6C876A75u, 0x6CD616F3u, 0xD81A5A74u, 0x00A2F90Cu, 0xB46EB58Bu },
    { 0x00000000u, 0x6D93E4EBu, 0xDB27C9D6u, 0xB6B42D3Du, 0xB3A3E55Du, 0xDE3001B6u, 0x68842C8Bu, 0x0517C860u,
      0x62ABBC4Bu, 0x0F3858A0u, 0xB98C759Du, 0xD41F9176u, 0xD1085916u, 0xBC9BBDFDu, 0x0A2F90C0u, 0x67BC742Bu },
    { 0x00000000u, 0xC5577896u, 0x8F4287DDu, 0x4A15FF4Bu, 0x1B69794Bu, 0xDE3E01DDu, 0x942BFE96u, 0x517C8600u,
      0x36D2F296u, 0xF3858A00u, 0xB990754Bu, 0x7CC70DDDu, 0x2DBB8BDDu, 0xE8ECF34Bu, 0xA2F90C00u, 0x67AE7496u },
    { 0x00000000u, 0x6DA5E52Cu, 0xDB4BCA58u, 0xB6EE2F74u, 0xB37BE241u, 0xDEDE076Du, 0x68302819u, 0x0595CD35u,
      0x631BB273u, 0x0EBE575Fu, 0xB850782Bu, 0xD5F59D07u, 0xD0605032u, 0xBDC5B51Eu, 0x0B2B9A6Au, 0x668E7F46u },
};

static const uint32_t g_shift_1024[8][16] = {
    { 0x00000000u, 0xFE314258u, 0xF98EF241u, 0x07BFB019u, 0xF6F19273u, 0x08C0D02Bu, 0x0F7F6032u, 0xF14E226Au,
      0xE80F5217u, 0x163E104Fu, 0x1181A056u, 0xEFB0E20Eu, 0x1EFEC064u, 0xE0CF823Cu, 0xE7703225u, 0x1941707Du },
    { 0x00000000u, 0xD5F2D2DFu, 0xAE09D34Fu, 0x7BFB0190u, 0x59FFD06Fu, 0x8C0D02B0u, 0xF7F60320u, 0x2204D1FFu,
      0xB3FFA0DEu, 0x660D7201u, 0x1DF67391u, 0xC804A14Eu, 0xEA0070B1u, 0x3FF2A26Eu, 0x4409A3FEu, 0x91FB7121u },
    { 0x00000000u, 0x6213374Du, 0xC4266E9Au, 0xA63559D7u, 0x8DA0ABC5u, 0xEFB39C88u, 0x4986C55Fu, 0x2B95F212u,
      0x1EAD217Bu, 0x7CBE1636u, 0xDA8B4FE1u, 0xB89878ACu, 0x930D8ABEu, 0xF11EBDF3u, 0x572BE424u, 0x3538D369u },
    { 0x00000000u, 0x3D5A42F6u, 0x7AB485ECu, 0x47EEC71Au, 0xF5690BD8u, 0xC833492Eu, 0x8FDD8E34u, 0xB287CCC2u,
      0xEF3E6141u, 0xD26423B7u, 0x958AE4ADu, 0xA8D0A65Bu, 0x1A576A99u, 0x270D286Fu, 0x60E3EF75u, 0x5DB9AD83u },
    { 0x00000000u, 0xDB90B473u, 0xB2CD1E17u, 0x695DAA64u, 0x60764ADFu, 0xBBE6FEACu, 0xD2BB54C8u, 0x092BE0BBu,
      0xC0EC95BEu, 0x1B7C21CDu, 0x72218BA9u, 0xA9B13FDAu, 0xA09ADF61u, 0x7B0A6B12u, 0x1257C176u, 0xC9C77505u },
    { 0x00000000u, 0x84355D8Du, 0x0D86CDEBu, 0x89B39066u, 0x1B0D9BD6u, 0x9F38C65Bu, 0x168B563Du, 0x92BE0BB0u,
      0x361B37ACu, 0xB22E6A21u, 0x3B9DFA47u, 0xBFA8A7CAu, 0x2D16AC7Au, 0xA923F1F7u, 0x20906191u, 0xA4A53C1Cu },
    { 0x00000000u, 0x6C366F58u, 0xD86CDEB0u, 0xB45AB1E8u, 0xB535CB91u, 0xD903A4C9u, 0x6D591521u, 0x016F7A79u,
      0x6F87E1D3u, 0x03B18E8Bu, 0xB7EB3F63u, 0xDBDD503Bu, 0xDAB22A42u, 0xB684451Au, 0x02DEF4F2u, 0x6EE89BAAu },
    { 0x00000000u, 0xDF0FC3A6u, 0xBBF3F1BDu, 0x64FC321Bu, 0x720B958Bu, 0xAD04562Du, 0xC9F86436u, 0x16F7A790u,
      0xE4172B16u, 0x3B18E8B0u, 0x5FE4DAABu, 0x80EB190Du, 0x961CBE9Du, 0x49137D3Bu, 0x2DEF4F20u, 0xF2E08C86u },
};

static const uint32_t g_shift_2048[8][16] = {
    { 0x00000000u, 0xF7506984u, 0xEB4CA5F9u, 0x1C1CCC7Du, 0xD3753D03u, 0x24255487u, 0x383998FAu, 0xCF69F17Eu,
      0xA3060CF7u, 0x54566573u, 0x484AA90Eu, 0xBF1AC08Au, 0x707331F4u, 0x87235870u, 0x9B3F940Du, 0x6C6FFD89u },
    { 0x00000000u, 0x43E06F1Fu, 0x87C0DE3Eu, 0xC420B121u, 0x0A6DCA8Du, 0x498DA592u, 0x8DAD14B3u, 0xCE4D7BACu,
      0x14DB951Au, 0x573BFA05u, 0x931B4B24u, 0xD0FB243Bu, 0x1EB65F97u, 0x5D563088u, 0x997681A9u, 0xDA96EEB6u },
    { 0x00000000u, 0x29B72A34u, 0x536E5468u, 0x7AD97E5Cu, 0xA6DCA8D0u, 0x8F6B82E4u, 0xF5B2FCB8u, 0xDC05D68Cu,
      0x48552751u, 0x61E20D65u, 0x1B3B7339u, 0x328C590Du, 0xEE898F81u, 0xC73EA5B5u, 0xBDE7DBE9u, 0x9450F1DDu },
    { 0x00000000u, 0x90AA4EA2u, 0x24B8EBB5u, 0xB412A517u, 0x4971D76Au, 0xD9DB99C8u, 0x6DC93CDFu, 0xFD63727Du,
      0x92E3AED4u, 0x0249E076u, 0xB65B4561u, 0x26F10BC3u, 0xDB9279BEu, 0x4B38371Cu, 0xFF2A920Bu, 0x6F80DCA9u },
    { 0x00000000u, 0x202B2B59u, 0x405656B2u, 0x607D7DEBu, 0x80ACAD64u, 0xA087863Du, 0xC0FAFBD6u, 0xE0D1D08Fu,
      0x04B52C39u, 0x249E0760u, 0x44E37A8Bu, 0x64C851D2u, 0x8419815Du, 0xA432AA04u, 0xC44FD7EFu, 0xE464FCB6u },
    { 0x00000000u, 0x096A5872u, 0x12D4B0E4u, 0x1BBEE896u, 0x25A961C8u, 0x2CC339BAu, 0x377DD12Cu, 0x3E17895Eu,
      0x4B52C390u, 0x42389BE2u, 0x59867374u, 0x50EC2B06u, 0x6EFBA258u, 0x6791FA2Au, 0x7C2F12BCu, 0x75454ACEu },
    { 0x00000000u, 0x96A58720u, 0x28A778B1u, 0xBE02FF91u, 0x514EF162u, 0xC7EB7642u, 0x79E989D3u, 0xEF4C0EF3u,
      0xA29DE2C4u, 0x343865E4u, 0x8A3A9A75u, 0x1C9F1D55u, 0xF3D313A6u, 0x65769486u, 0xDB746B17u, 0x4DD1EC37u },
    { 0x00000000u, 0x40D7B379u, 0x81AF66F2u, 0xC178D58Bu, 0x06B2BB15u, 0x4665086Cu, 0x871DDDE7u, 0xC7CA6E9Eu,
      0x0D65762Au, 0x4DB2C553u, 0x8CCA10D8u, 0xCC1DA3A1u, 0x0BD7CD3Fu, 0x4B007E46u, 0x8A78ABCDu, 0xCAAF18B4u },
};

static const uint32_t g_shift_3072[8][16] = {
    { 0x00000000u, 0xDADA9A0Bu, 0xB05942E7u, 0x6A83D8ECu, 0x655EF33Fu, 0xBF846934u, 0xD507B1D8u, 0x0FDD2BD3u,
      0xCABDE67Eu, 0x10677C75u, 0x7AE4A499u, 0xA03E3E92u, 0xAFE31541u, 0x75398F4Au, 0x1FBA57A6u, 0xC560CDADu },
    { 0x00000000u, 0x9097BA0Du, 0x24C302EBu, 0xB454B8E6u, 0x498605D6u, 0xD911BFDBu, 0x6D45073Du, 0xFDD2BD30u,
      0x930C0BACu, 0x039BB1A1u, 0xB7CF0947u, 0x2758B34Au, 0xDA8A0E7Au, 0x4A1DB477u, 0xFE490C91u, 0x6EDEB69Cu },
    { 0x00000000u, 0x23F461A9u, 0x47E8C352u, 0x641CA2FBu, 0x8FD186A4u, 0xAC25E70Du, 0xC83945F6u, 0xEBCD245Fu,
      0x1A4F7BB9u, 0x39BB1A10u, 0x5DA7B8EBu, 0x7E53D942u, 0x959EFD1Du, 0xB66A9CB4u, 0xD2763E4Fu, 0xF1825FE6u },
    { 0x00000000u, 0x349EF772u, 0x693DEEE4u, 0x5DA31996u, 0xD27BDDC8u, 0xE6E52ABAu, 0xBB46332Cu, 0x8FD8C45Eu,
      0xA11BCD61u, 0x95853A13u, 0xC8262385u, 0xFCB8D4F7u, 0x736010A9u, 0x47FEE7DBu, 0x1A5DFE4Du, 0x2EC3093Fu },
    { 0x00000000u, 0x47DBEC33u, 0x8FB7D866u, 0xC86C3455u, 0x1A83C63Du, 0x5D582A0Eu, 0x95341E5Bu, 0xD2EFF268u,
      0x35078C7Au, 0x72DC6049u, 0xBAB0541Cu, 0xFD6BB82Fu, 0x2F844A47u, 0x685FA674u, 0xA0339221u, 0xE7E87E12u },
    { 0x00000000u, 0x6A0F18F4u, 0xD41E31E8u, 0xBE11291Cu, 0xADD01521u, 0xC7DF0DD5u, 0x79CE24C9u, 0x13C13C3Du,
      0x5E4C5CB3u, 0x34434447u, 0x8A526D5Bu, 0xE05D75AFu, 0xF39C4992u, 0x99935166u, 0x2782787Au, 0x4D8D608Eu },
    { 0x00000000u, 0xBC98B966u, 0x7CDD043Du, 0xC045BD5Bu, 0xF9BA087Au, 0x4522B11Cu, 0x85670C47u, 0x39FFB521u,
      0xF6986605u, 0x4A00DF63u, 0x8A456238u, 0x36DDDB5Eu, 0x0F226E7Fu, 0xB3BAD719u, 0x73FF6A42u, 0xCF67D324u },
    { 0x00000000u, 0xE8DCBAFBu, 0xD4550307u, 0x3C89B9FCu, 0xAD4670FFu, 0x459ACA04u, 0x791373F8u, 0x91CFC903u,
      0x5F60970Fu, 0xB7BC2DF4u, 0x8B359408u, 0x63E92EF3u, 0xF226E7F0u, 0x1AFA5D0Bu, 0x2673E4F7u, 0xCEAF5E0Cu },
};

static inline uint32_t xvol_shift_nibble(const uint32_t t[8][16], uint32_t c) {
    return t[0][c & 0xFu] ^ t[1][(c >> 4) & 0xFu] ^
           t[2][(c >> 8) & 0xFu] ^ t[3][(c >> 12) & 0xFu] ^
           t[4][(c >> 16) & 0xFu] ^ t[5][(c >> 20) & 0xFu] ^
           t[6][(c >> 24) & 0xFu] ^ t[7][(c >> 28) & 0xFu];
}

#else

/* Slice-by-8 tables, built once on first use. Still far better than
 * byte-at-a-time, and only reached on hardware without the instruction. */
static uint32_t g_table[8][256];
static pthread_once_t g_table_once = PTHREAD_ONCE_INIT;

static void build_table(void) {
    for (unsigned i = 0; i < 256; i++) {
        uint32_t crc = i;
        for (int k = 0; k < 8; k++)
            crc = (crc & 1) ? (crc >> 1) ^ 0x82F63B78u : (crc >> 1);
        g_table[0][i] = crc;
    }
    for (unsigned i = 0; i < 256; i++) {
        uint32_t crc = g_table[0][i];
        for (int j = 1; j < 8; j++) {
            crc = g_table[0][crc & 0xFF] ^ (crc >> 8);
            g_table[j][i] = crc;
        }
    }
}

#endif

uint32_t xvolume_crc32c(uint32_t crc, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;

#if XVOLUME_CRC32C_HW
    /* 4-way parallel 4 KiB blocks (4 x 1024B) saturate multi-pipeline hardware
     * CRC units on Apple Silicon and x86-64 SSE4.2. memcpy avoids UB on
     * unaligned network buffer slices; the compiler lowers it to a single load. */
    while (len >= 4096) {
        uint32_t c0 = crc;
        uint32_t c1 = 0;
        uint32_t c2 = 0;
        uint32_t c3 = 0;
        const uint8_t *p0 = p;
        const uint8_t *p1 = p + 1024;
        const uint8_t *p2 = p + 2048;
        const uint8_t *p3 = p + 3072;
        for (size_t i = 0; i < 1024; i += 8) {
            uint64_t v0, v1, v2, v3;
            memcpy(&v0, p0 + i, 8);
            memcpy(&v1, p1 + i, 8);
            memcpy(&v2, p2 + i, 8);
            memcpy(&v3, p3 + i, 8);
            c0 = xvol_crc32c_u64(c0, v0);
            c1 = xvol_crc32c_u64(c1, v1);
            c2 = xvol_crc32c_u64(c2, v2);
            c3 = xvol_crc32c_u64(c3, v3);
        }
        crc = xvol_shift_nibble(g_shift_3072, c0) ^
              xvol_shift_nibble(g_shift_2048, c1) ^
              xvol_shift_nibble(g_shift_1024, c2) ^ c3;
        p += 4096;
        len -= 4096;
    }

    /* 4-way parallel 1 KiB blocks (4 x 256B) for mid-sized PDUs and remainders. */
    while (len >= 1024) {
        uint32_t c0 = crc;
        uint32_t c1 = 0;
        uint32_t c2 = 0;
        uint32_t c3 = 0;
        const uint8_t *p0 = p;
        const uint8_t *p1 = p + 256;
        const uint8_t *p2 = p + 512;
        const uint8_t *p3 = p + 768;
        for (size_t i = 0; i < 256; i += 8) {
            uint64_t v0, v1, v2, v3;
            memcpy(&v0, p0 + i, 8);
            memcpy(&v1, p1 + i, 8);
            memcpy(&v2, p2 + i, 8);
            memcpy(&v3, p3 + i, 8);
            c0 = xvol_crc32c_u64(c0, v0);
            c1 = xvol_crc32c_u64(c1, v1);
            c2 = xvol_crc32c_u64(c2, v2);
            c3 = xvol_crc32c_u64(c3, v3);
        }
        crc = xvol_shift_nibble(g_shift_768, c0) ^
              xvol_shift_nibble(g_shift_512, c1) ^
              xvol_shift_nibble(g_shift_256, c2) ^ c3;
        p += 1024;
        len -= 1024;
    }

    while (len >= 8) {
        uint64_t chunk;
        memcpy(&chunk, p, 8);
        crc = xvol_crc32c_u64(crc, chunk);
        p += 8;
        len -= 8;
    }
    if (len & 4) {
        uint32_t chunk;
        memcpy(&chunk, p, 4);
        crc = xvol_crc32c_u32(crc, chunk);
        p += 4;
    }
    if (len & 2) {
        uint16_t chunk;
        memcpy(&chunk, p, 2);
        crc = xvol_crc32c_u16(crc, chunk);
        p += 2;
    }
    if (len & 1) {
        crc = xvol_crc32c_u8(crc, *p);
    }
#else
    pthread_once(&g_table_once, build_table);
    while (len >= 8) {
        uint32_t lo;
        uint32_t hi;
        memcpy(&lo, p, 4);
        memcpy(&hi, p + 4, 4);
        lo ^= crc;
        crc = g_table[7][lo & 0xFF] ^ g_table[6][(lo >> 8) & 0xFF] ^
              g_table[5][(lo >> 16) & 0xFF] ^ g_table[4][(lo >> 24) & 0xFF] ^
              g_table[3][hi & 0xFF] ^ g_table[2][(hi >> 8) & 0xFF] ^
              g_table[1][(hi >> 16) & 0xFF] ^ g_table[0][(hi >> 24) & 0xFF];
        p += 8;
        len -= 8;
    }
    while (len--) crc = g_table[0][(crc ^ *p++) & 0xFF] ^ (crc >> 8);
#endif

    return crc;
}
